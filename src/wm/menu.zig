//! Window Maker's menus (menu.c, with the menu parts of framewin.c): the
//! menu model with its "brother" copy, realization (sizes), painting,
//! selection and cascades, moving and scrolling, and the modal loops of
//! menu.c (menuMouseDown, menuTitleMouseDown, wMenuScroll, keyboardMenu)
//! turned into state machines that the compositor feeds with events.
//!
//! Nothing here knows about the scene graph: the compositor (menus.zig)
//! shows every menu that is mapped at (frame_x, frame_y) with `render`,
//! and answers the questions in `Hooks` (heads, the pointer, which menu
//! is under it, stacking and timers).

const std = @import("std");
const raster = @import("../render/raster.zig");
const font = @import("../render/font.zig");
const texture = @import("texture.zig");
const pixmaps = @import("pixmaps.zig");
const defaults = @import("../config/defaults.zig");
const Allocator = std.mem.Allocator;
const Color = raster.Color;

/// MENU_INDICATOR_SPACE.
pub const indicator_space = 12;
/// MENU_SELECT_DELAY.
pub const select_delay = 200;
/// MENU_JUMP_BACK_DELAY.
pub const jump_back_delay = 400;
/// MOVE_THRESHOLD.
pub const move_threshold = 5;
/// MENU_SCROLL_BORDER.
const scroll_border = 5;
/// TITLEBAR_EXTEND_SPACE.
const titlebar_extend_space = 4;

/// menuScrollParameters: steps and delay per MenuScrollSpeed.
pub fn scrollParams(speed: defaults.Speed) struct { steps: i32, delay: u32 } {
    return switch (speed) {
        .ultra_fast => .{ .steps = 14, .delay = 1 },
        .fast => .{ .steps = 10, .delay = 5 },
        .medium => .{ .steps = 6, .delay = 5 },
        .slow => .{ .steps = 4, .delay = 6 },
        else => .{ .steps = 1, .delay = 8 },
    };
}

pub const Indicator = enum(u5) {
    none,
    diamond,
    check,
    miniwindow,
    hidden,
    shaded,
    snap_v,
    snap_h,
    central,
    snap_rh,
    snap_lh,
    snap_th,
    snap_bh,
    snap_tl,
    snap_tr,
    snap_bl,
    snap_br,
    snap_tiled,

    /// The indicators with diagonals as lines (x0, y0, x1, y1, width) in
    /// their bitmap's pixels, for scaled chrome; the others are made of
    /// rectangles and stay sharp when made bigger.
    fn strokes(i: Indicator) ?[]const [5]f32 {
        return switch (i) {
            .diamond => &.{ .{ 4.5, 1.5, 7.5, 4.5, 2 }, .{ 7.5, 4.5, 4.5, 7.5, 2 }, .{ 4.5, 7.5, 1.5, 4.5, 2 }, .{ 1.5, 4.5, 4.5, 1.5, 2 } },
            .check => &.{ .{ 1, 2, 1, 8, 2 }, .{ 1.5, 7.5, 8, 1, 1.6 } },
            else => null,
        };
    }

    fn bitmap(i: Indicator) ?pixmaps.Xbm {
        return switch (i) {
            .none => null,
            .diamond => pixmaps.menu_radio_indicator,
            .check => pixmaps.menu_check_indicator,
            .miniwindow => pixmaps.menu_mini_indicator,
            .hidden => pixmaps.menu_hide_indicator,
            .shaded => pixmaps.menu_shade_indicator,
            .snap_v => pixmaps.menu_snap_v_indicator,
            .snap_h => pixmaps.menu_snap_h_indicator,
            .central => pixmaps.menu_central_indicator,
            .snap_rh => pixmaps.menu_snap_rh_indicator,
            .snap_lh => pixmaps.menu_snap_lh_indicator,
            .snap_th => pixmaps.menu_snap_th_indicator,
            .snap_bh => pixmaps.menu_snap_bh_indicator,
            .snap_tl => pixmaps.menu_snap_tl_indicator,
            .snap_tr => pixmaps.menu_snap_tr_indicator,
            .snap_bl => pixmaps.menu_snap_bl_indicator,
            .snap_br => pixmaps.menu_snap_br_indicator,
            .snap_tiled => pixmaps.menu_snap_tiled_indicator,
        };
    }
};

pub const Callback = *const fn (menu: *Menu, entry: *Entry) void;

/// WMenuEntry. Shared by a menu and its brother.
pub const Entry = struct {
    order: i32,
    text: []u8,
    rtext: ?[]u8 = null,
    callback: ?Callback = null,
    /// clientdata, and the function that frees it.
    data: usize = 0,
    free_data: ?*const fn (gpa: Allocator, data: usize) void = null,
    cascade: i32 = -1,
    enabled: bool = true,
    indicator: bool = false,
    indicator_on: bool = false,
    indicator_type: Indicator = .none,
    editable: bool = false,

    pub fn setText(e: *Entry, gpa: Allocator, text: []const u8) !void {
        const t = try gpa.dupe(u8, text);
        gpa.free(e.text);
        e.text = t;
    }

    /// Takes ownership of `rtext`.
    pub fn setRtext(e: *Entry, gpa: Allocator, rtext: ?[]u8) void {
        if (e.rtext) |r| gpa.free(r);
        e.rtext = rtext;
    }
};

pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };
pub const Point = struct { x: i32, y: i32 };

/// The look: the WScreen fields menus are drawn with.
pub const Style = struct {
    title_font: *font.WMFont,
    entry_font: *font.WMFont,
    title_texture: *const texture.Texture,
    item_texture: *const texture.Texture,
    /// menu_item_auxtexture: a solid texture of the item colour, whose
    /// bevel colours draw the entry frames.
    aux_texture: texture.Texture,
    title_color: defaults.Color,
    text_color: defaults.Color,
    disabled_color: defaults.Color,
    highlight_color: defaults.Color,
    highlight_text_color: defaults.Color,
    border_color: defaults.Color,
    border_width: i32 = 1,
    title_clearance: i32 = 0,
    title_min_height: i32 = 0,
    title_max_height: i32 = 0x7fffffff,
    text_clearance: i32 = 0,
    menu_style: defaults.MenuStyle = .normal,
    title_style: texture.TitleStyle = .new,
    close_button: *const pixmaps.Pixmap,
};

/// The WPreferences fields menus read.
pub const Prefs = struct {
    wrap_menus: bool = false,
    align_menus: bool = false,
    scrollable_menus: bool = true,
    scroll_speed: defaults.Speed = .fast,
    vi_key_menus: bool = false,
    dblclick_time: u32 = 250,
};

pub const Timer = enum { select_delay, scroll, jump_back };

/// What menus ask the compositor.
pub const Hooks = struct {
    ctx: *anyopaque,
    /// wGetRectForHead(wGetHeadForPointerLocation()).
    head_for_pointer: *const fn (ctx: *anyopaque) Rect,
    /// wGetRectForHead(wGetHeadForPoint(x, y)).
    head_for_point: *const fn (ctx: *anyopaque, x: i32, y: i32) Rect,
    pointer: *const fn (ctx: *anyopaque) Point,
    /// scr->scr_width.
    screen_width: *const fn (ctx: *anyopaque) i32,
    /// The topmost mapped menu whose frame (border included) holds the
    /// point, as XQueryPointer's child window finds it.
    menu_at: *const fn (ctx: *anyopaque, x: i32, y: i32) ?*Menu,
    raise: *const fn (ctx: *anyopaque, m: *Menu) void,
    lower: *const fn (ctx: *anyopaque, m: *Menu) void,
    /// ChangeStackingLevel to the normal level (lowered) or back.
    set_level: *const fn (ctx: *anyopaque, m: *Menu, lowered: bool) void,
    arm_timer: *const fn (ctx: *anyopaque, t: Timer, ms: u32) void,
    cancel_timer: *const fn (ctx: *anyopaque, t: Timer) void,
    /// A menu is going away: drop anything that refers to it.
    destroyed: *const fn (ctx: *anyopaque, m: *Menu) void,
};

/// What all menus share: allocator, look, preferences, hooks, and the
/// state of the modal loops.
pub const Context = struct {
    gpa: Allocator,
    style: Style,
    prefs: Prefs = .{},
    hooks: Hooks,
    /// app_menu_x/y: where new menus start.
    app_menu_x: i32 = 0,
    app_menu_y: i32 = 0,

    tracker: ?Tracker = null,
    title_grab: ?TitleGrab = null,
    close_grab: ?CloseGrab = null,
    scroll: ?Scroll = null,
    keynav: ?KeyNav = null,
    /// The menu whose autoscroll timer (menu->timer) is armed, and which
    /// callback it runs.
    scroll_timer: ?struct { menu: *Menu, drag: bool } = null,
    /// The pending jump back (callback_leaving).
    jump_back: ?struct { menu: *Menu, ox: i32, oy: i32 } = null,
    /// scr->flags.jump_back_pending.
    jump_back_pending: bool = false,
    /// Whoever builds menus with commands (the root menu loader), for
    /// entry callbacks to find.
    owner: ?*anyopaque = null,

    fn h(ctx: *Context) *const Hooks {
        return &ctx.hooks;
    }

    /// Whether a pointer grab of the menus is running.
    pub fn grabbing(ctx: *const Context) bool {
        return ctx.tracker != null or ctx.title_grab != null or ctx.close_grab != null;
    }
};

pub const Menu = struct {
    ctx: *Context,
    parent: ?*Menu = null,
    brother: *Menu = undefined,
    title: ?[]u8 = null,
    /// The original's entries; the brother reads them through `entries()`.
    own_entries: std.ArrayList(*Entry) = .empty,
    cascades: std.ArrayList(?*Menu) = .empty,
    timestamp: i64 = 0,
    frame_x: i32 = 0,
    frame_y: i32 = 0,
    selected: i32 = -1,
    entry_height: i32 = 0,
    /// menu->menu->width (the frame core is as wide).
    width: i32 = 0,
    /// frame->top_width.
    top_width: i32 = 0,
    /// Created as a main menu (WMMainMenuLevel), not a submenu.
    main_menu: bool,
    titled: bool,
    realized: bool = false,
    app_menu: bool = false,
    mapped: bool = false,
    buttoned: bool = false,
    open_to_left: bool = false,
    lowered: bool = false,
    is_brother: bool = false,
    shaded: bool = false,
    /// The scroll timer is for this menu (menu->timer != NULL).
    timer: bool = false,
    /// A jump back is pending for this menu (menu->jump_back != NULL).
    has_jump_back: bool = false,
    /// The close button is drawn pushed.
    close_pushed: bool = false,
    on_destroy: ?*const fn (m: *Menu) void = null,
    on_edit: ?*const fn (m: *Menu, e: *Entry) void = null,
    /// For the compositor: which menu this is, and its scene node.
    tag: usize = 0,
    node: ?*anyopaque = null,
    /// Bumped whenever the menu looks different.
    version: u32 = 0,

    /// wMenuCreate: a menu and its brother. A null title makes an
    /// untitled menu.
    pub fn create(ctx: *Context, title: ?[]const u8, main_menu: bool) !*Menu {
        const m = try createOne(ctx, title, main_menu);
        errdefer m.destroyOne();
        const b = try createOne(ctx, title, main_menu);
        m.brother = b;
        b.brother = m;
        b.is_brother = true;
        return m;
    }

    fn createOne(ctx: *Context, title: ?[]const u8, main_menu: bool) !*Menu {
        const m = try ctx.gpa.create(Menu);
        errdefer ctx.gpa.destroy(m);
        m.* = .{
            .ctx = ctx,
            .main_menu = main_menu,
            .titled = title != null,
            .title = if (title) |t| try ctx.gpa.dupe(u8, t) else null,
            .frame_x = ctx.app_menu_x,
            .frame_y = ctx.app_menu_y,
        };
        return m;
    }

    /// wMenuCreateForApp.
    pub fn createForApp(ctx: *Context, title: ?[]const u8, main_menu: bool) !*Menu {
        const m = try create(ctx, title, main_menu);
        m.app_menu = true;
        m.brother.app_menu = true;
        return m;
    }

    pub fn entries(m: *const Menu) []*Entry {
        const o = if (m.is_brother) m.brother else m;
        return o.own_entries.items;
    }

    pub fn count(m: *const Menu) i32 {
        return @intCast(m.entries().len);
    }

    pub fn entry(m: *const Menu, i: i32) *Entry {
        return m.entries()[@intCast(i)];
    }

    pub fn cascadeOf(m: *const Menu, e: *const Entry) ?*Menu {
        if (e.cascade < 0 or e.cascade >= m.cascades.items.len) return null;
        return m.cascades.items[@intCast(e.cascade)];
    }

    pub fn changed(m: *Menu) void {
        m.version +%= 1;
    }

    fn orig(m: *Menu) *Menu {
        return if (m.is_brother) m.brother else m;
    }

    /// MENUW and MENUH.
    pub fn outerWidth(m: *const Menu) i32 {
        return m.width + 2 * m.ctx.style.border_width;
    }

    /// frame->core->height.
    pub fn coreHeight(m: *const Menu) i32 {
        if (m.shaded) return m.top_width - 1;
        return m.top_width + m.count() * m.entry_height - 1;
    }

    pub fn outerHeight(m: *const Menu) i32 {
        return m.coreHeight() + 2 * m.ctx.style.border_width;
    }

    /// The close button shows (torn off) and fits.
    pub fn closeButtonShown(m: *const Menu) bool {
        return m.titled and m.buttoned and m.width >= m.top_width * 2;
    }

    // ---- entries ----

    /// wMenuInsertCallback; a negative or too large index appends. The
    /// text is copied.
    pub fn insertCallback(m: *Menu, index: i32, text: []const u8, callback: ?Callback, data: usize) !*Entry {
        const o = m.orig();
        const gpa = m.ctx.gpa;
        o.realized = false;
        o.brother.realized = false;
        const e = try gpa.create(Entry);
        errdefer gpa.destroy(e);
        e.* = .{ .order = 0, .text = try gpa.dupe(u8, text), .callback = callback, .data = data };
        errdefer gpa.free(e.text);
        const n = o.count();
        if (index < 0 or index >= n) {
            e.order = n;
            try o.own_entries.append(gpa, e);
        } else {
            e.order = index;
            try o.own_entries.insert(gpa, @intCast(index), e);
            for (o.own_entries.items[@intCast(index + 1)..]) |x| x.order += 1;
        }
        return e;
    }

    pub fn addCallback(m: *Menu, text: []const u8, callback: ?Callback, data: usize) !*Entry {
        return m.insertCallback(-1, text, callback, data);
    }

    /// wMenuEntrySetCascade.
    pub fn setCascade(m: *Menu, e: *Entry, cascade: *Menu) !void {
        std.debug.assert(!m.is_brother);
        const gpa = m.ctx.gpa;
        const b = m.brother;
        if (e.cascade >= 0) {
            m.realized = false;
            b.realized = false;
        }
        cascade.parent = m;
        cascade.brother.parent = b;
        var done = false;
        for (m.cascades.items, 0..) |slot, i| {
            if (slot == null) {
                m.cascades.items[i] = cascade;
                b.cascades.items[i] = cascade.brother;
                e.cascade = @intCast(i);
                done = true;
                break;
            }
        }
        if (!done) {
            e.cascade = @intCast(m.cascades.items.len);
            try m.cascades.append(gpa, cascade);
            try b.cascades.append(gpa, cascade.brother);
        }
        if (m.lowered) {
            cascade.lowered = true;
            m.ctx.hooks.set_level(m.ctx.hooks.ctx, cascade, true);
            cascade.brother.lowered = true;
            m.ctx.hooks.set_level(m.ctx.hooks.ctx, cascade.brother, true);
        }
        if (!m.realized) try m.realize();
    }

    /// wMenuEntryRemoveCascade.
    pub fn removeCascade(m: *Menu, e: *Entry) void {
        std.debug.assert(!m.is_brother);
        if (e.cascade < 0 or e.cascade >= m.cascades.items.len) return;
        const i: usize = @intCast(e.cascade);
        if (m.cascades.items[i]) |c| {
            c.destroy(true);
            m.cascades.items[i] = null;
            m.brother.cascades.items[i] = null;
            e.cascade = -1;
        }
    }

    fn freeEntry(gpa: Allocator, e: *Entry) void {
        gpa.free(e.text);
        if (e.rtext) |r| gpa.free(r);
        if (e.free_data) |f| if (e.data != 0) f(gpa, e.data);
        gpa.destroy(e);
    }

    /// wMenuRemoveItem.
    pub fn removeItem(m: *Menu, index: i32) void {
        if (m.is_brother) return m.brother.removeItem(index);
        if (index >= m.count() or index < 0) return;
        const e = m.entry(index);
        m.removeCascade(e);
        _ = m.own_entries.orderedRemove(@intCast(index));
        for (m.own_entries.items[@intCast(index)..]) |x| x.order -= 1;
        freeEntry(m.ctx.gpa, e);
    }

    /// wMenuSetEnabled.
    pub fn setEnabled(m: *Menu, index: i32, enable: bool) void {
        if (index >= m.count()) return;
        m.entry(index).enabled = enable;
        m.changed();
        m.brother.changed();
    }

    /// wMenuDestroy.
    pub fn destroy(m: *Menu, recurse: bool) void {
        const ctx = m.ctx;
        const gpa = ctx.gpa;
        m.stopTimer();
        if (m.on_destroy) |f| f(m);
        if (!m.is_brother) {
            for (m.own_entries.items) |e| freeEntry(gpa, e);
            if (recurse) {
                for (m.cascades.items) |slot| if (slot) |c| {
                    if (c.is_brother) c.brother.destroy(recurse) else c.destroy(recurse);
                };
            }
            m.own_entries.deinit(gpa);
            m.brother.destroyOne();
        }
        m.destroyOne();
    }

    fn destroyOne(m: *Menu) void {
        const ctx = m.ctx;
        ctx.hooks.destroyed(ctx.hooks.ctx, m);
        forgetMenu(ctx, m);
        if (ctx.scroll_timer) |t| if (t.menu == m) {
            ctx.hooks.cancel_timer(ctx.hooks.ctx, .scroll);
            ctx.scroll_timer = null;
        };
        if (ctx.jump_back) |j| if (j.menu == m) {
            ctx.hooks.cancel_timer(ctx.hooks.ctx, .jump_back);
            ctx.jump_back = null;
            ctx.jump_back_pending = false;
        };
        m.cascades.deinit(ctx.gpa);
        if (m.title) |t| ctx.gpa.free(t);
        ctx.gpa.destroy(m);
    }

    // ---- realization ----

    /// The frame's title bar height (wFrameWindowUpdateBorders).
    fn titleHeight(m: *const Menu) i32 {
        if (!m.titled) return 0;
        const s = &m.ctx.style;
        var th: i32 = @as(i32, @intCast(s.title_font.height)) + (s.title_clearance + titlebar_extend_space) * 2;
        if (th > s.title_max_height) th = s.title_max_height;
        if (th < s.title_min_height) th = s.title_min_height;
        return th;
    }

    /// wMenuRealize, for the menu and its brother.
    pub fn realize(m: *Menu) !void {
        try m.realizeOne();
        try m.brother.realizeOne();
    }

    fn realizeOne(m: *Menu) !void {
        const s = &m.ctx.style;
        m.top_width = m.titleHeight();
        var twidth: i32 = 0;
        if (m.titled) {
            twidth = try s.title_font.widthOfString(m.title.?);
            twidth += m.top_width + @as(i32, if (s.title_style == .new) 16 else 8);
        }
        const eheight: i32 = @as(i32, @intCast(s.entry_font.height)) + 6 + s.text_clearance * 2;
        m.entry_height = eheight;
        var mrwidth: i32 = 0;
        var mwidth: i32 = 0;
        for (m.entries()) |e| {
            var width = try s.entry_font.widthOfString(e.text) + 10;
            if (e.indicator) width += indicator_space;
            if (width > mwidth) mwidth = width;
            const rwidth: i32 = if (e.rtext) |r|
                try s.entry_font.widthOfString(r) + 10
            else if (e.cascade >= 0) 16 else 4;
            if (rwidth > mrwidth) mrwidth = rwidth;
        }
        mwidth += mrwidth;
        if (mwidth < twidth) mwidth = twidth;
        m.width = mwidth;
        m.realized = true;
        m.changed();
    }

    pub fn ensureRealized(m: *Menu) void {
        if (!m.realized) m.realize() catch {};
    }

    // ---- mapping ----

    /// wMenuMapAt. With `keyboard`, keyboard navigation starts.
    pub fn mapAt(m: *Menu, x_: i32, y_: i32, keyboard: bool) void {
        var x = x_;
        var y = y_;
        m.ensureRealized();
        if (!m.mapped) {
            if (m.ctx.prefs.wrap_menus) {
                const r = m.ctx.hooks.head_for_pointer(m.ctx.hooks.ctx);
                if (x < r.x) x = r.x;
                if (y < r.y) y = r.y;
                if (x + m.outerWidth() > r.x + r.w) x = r.x + r.w - m.outerWidth();
                if (y + m.outerHeight() > r.y + r.h) y = r.y + r.h - m.outerHeight();
            }
            m.frame_x = x;
            m.frame_y = y;
            m.mapped = true;
            m.changed();
            m.ctx.hooks.raise(m.ctx.hooks.ctx, m);
        } else {
            m.selectEntry(0);
        }
        if (keyboard) KeyNav.start(m);
    }

    /// wMenuMapCopyAt.
    pub fn mapCopyAt(m: *Menu, x: i32, y: i32) void {
        m.brother.mapAt(x, y, false);
    }

    /// wMenuMap.
    pub fn map(m: *Menu) void {
        m.ensureRealized();
        if (m.app_menu and m.parent == null) {
            m.frame_x = m.ctx.app_menu_x;
            m.frame_y = m.ctx.app_menu_y;
        }
        m.mapped = true;
        m.changed();
        m.ctx.hooks.raise(m.ctx.hooks.ctx, m);
    }

    /// wMenuUnmap.
    pub fn unmap(m: *Menu) void {
        m.buttoned = false;
        m.mapped = false;
        m.open_to_left = false;
        m.shaded = false;
        m.close_pushed = false;
        for (m.cascades.items) |slot| if (slot) |c| {
            if (c.mapped and !c.buttoned) c.unmap();
        };
        m.selected = -1;
        m.changed();
    }

    // ---- selection ----

    /// selectEntry: selects entry_no (-1 for none), mapping its cascade.
    pub fn selectEntry(m: *Menu, entry_no: i32) void {
        if (m.entries().len == 0) return;
        if (entry_no >= m.count()) return;
        const old = m.selected;
        m.selected = entry_no;
        if (old == entry_no) return;
        m.changed();
        if (old >= 0) {
            const e = m.entry(old);
            if (m.cascadeOf(e)) |c| {
                if (!c.buttoned) c.unmap();
            }
        }
        if (entry_no < 0) {
            m.selected = -1;
            return;
        }
        const e = m.entry(entry_no);
        if (e.cascade >= 0 and m.cascades.items.len > 0 and e.enabled) {
            var sub = m.cascadeOf(e);
            if (sub) |s| if (s.is_brother) {
                sub = s.brother;
            };
            if (e.callback) |cb| {
                if (m.is_brother) {
                    if (sub == null or !sub.?.mapped) cb(m.brother, e);
                } else {
                    if (sub == null or !sub.?.buttoned) cb(m, e);
                }
            }
            // The callback may have replaced the cascade.
            const c = m.cascadeOf(e) orelse return;
            if (!c.mapped) {
                c.ensureRealized();
                var x: i32 = undefined;
                if (m.ctx.prefs.wrap_menus) {
                    if (m.open_to_left) c.open_to_left = true;
                    if (c.open_to_left) {
                        x = m.frame_x - c.outerWidth();
                        if (x < 0) {
                            x = 0;
                            c.open_to_left = false;
                        }
                    } else {
                        x = m.frame_x + m.outerWidth();
                        if (x + c.outerWidth() >= m.ctx.hooks.screen_width(m.ctx.hooks.ctx)) {
                            x = m.frame_x - c.outerWidth();
                            c.open_to_left = true;
                        }
                    }
                } else x = m.frame_x + m.outerWidth();
                var y: i32 = undefined;
                if (m.ctx.prefs.align_menus) {
                    y = m.frame_y;
                } else {
                    y = m.frame_y + m.entry_height * entry_no;
                    if (m.titled) y += m.top_width;
                    if (c.titled) y -= c.top_width;
                }
                c.mapAt(x, y, false);
                c.parent = m;
            } else return;
        }
    }

    /// closeCascade.
    pub fn closeCascade(m: *Menu) void {
        var parent = m.parent;
        if (m.is_brother or (!m.buttoned and (!m.app_menu or m.parent != null))) {
            m.selectEntry(-1);
            m.unmap();
            while (parent) |p| {
                if (!((p.parent != null or !p.app_menu or p.is_brother) and !p.buttoned)) break;
                p.selectEntry(-1);
                p.unmap();
                parent = p.parent;
            }
            if (parent) |p| p.selectEntry(-1);
        }
    }

    /// closeBrotherCascadesOf.
    fn closeBrotherCascadesOf(m: *Menu) void {
        for (m.cascades.items) |slot| {
            const c = slot orelse continue;
            const tmp = if (c.is_brother) c else c.brother;
            if (tmp.mapped) {
                if (tmp.parent) |p| p.selectEntry(-1);
                tmp.closeBrotherCascadesOf();
                break;
            }
        }
    }

    /// parentMenu: the menu at the top of the mapped chain of cascades
    /// this one belongs to (or itself when torn off).
    pub fn parentMenu(m_: *Menu) *Menu {
        var m = m_;
        if (m.buttoned) return m;
        while (m.parent) |parent| {
            if (!parent.mapped or parent.selected < 0) break;
            const e = parent.entry(parent.selected);
            if (!e.enabled or e.cascade < 0 or parent.cascades.items.len == 0 or parent.cascadeOf(e) != m) break;
            m = parent;
            if (m.buttoned) break;
        }
        return m;
    }

    /// raiseMenus.
    fn raiseMenus(m: *Menu, submenus: i32) void {
        m.ctx.hooks.raise(m.ctx.hooks.ctx, m);
        if (submenus > 0 and m.selected >= 0) {
            if (m.cascadeOf(m.entry(m.selected))) |c| {
                if (c.mapped and !c.buttoned) c.raiseMenus(submenus);
            }
        }
        if (submenus < 0 and !m.buttoned) if (m.parent) |p| if (p.mapped) p.raiseMenus(submenus);
    }

    // ---- moving ----

    /// wMenuMove.
    pub fn move(m: *Menu, x: i32, y: i32, submenus: i32) void {
        m.frame_x = x;
        m.frame_y = y;
        m.changed();
        const align_menus = m.ctx.prefs.align_menus;
        if (submenus > 0 and m.selected >= 0) {
            if (m.cascadeOf(m.entry(m.selected))) |c| {
                if (c.mapped and !c.buttoned) {
                    if (align_menus) {
                        c.move(x + m.outerWidth(), y, submenus);
                    } else c.move(x + m.outerWidth(), y + c.entry_height * m.selected, submenus);
                }
            }
        }
        if (submenus < 0) if (m.parent) |p| if (p.mapped and !p.buttoned) {
            if (align_menus) {
                p.move(x - p.outerWidth(), y, submenus);
            } else p.move(x - p.outerWidth(), m.frame_y - p.entry_height * p.selected, submenus);
        };
    }

    /// move_menus: moves the chain so this menu lands at (x, y).
    fn moveMenus(m_: *Menu, x_: i32, y_: i32) void {
        var m = m_;
        var x = x_;
        var y = y_;
        while (m.parent) |p| {
            m = p;
            x -= m.outerWidth();
            if (!m.ctx.prefs.align_menus and m.selected >= 0) y -= m.selected * m.entry_height;
        }
        m.move(x, y, 1);
    }

    /// makeVisible: brings the selected entry onto the head.
    fn makeVisible(m: *Menu) void {
        const r = m.ctx.hooks.head_for_pointer(m.ctx.hooks.ctx);
        if (m.count() < 0) return;
        const x1 = m.frame_x;
        const y1 = m.frame_y + m.top_width + m.selected * m.entry_height;
        const x2 = x1 + m.outerWidth();
        const y2 = y1 + m.entry_height;
        var nx = x1;
        var ny = y1;
        if (x1 < r.x) {
            nx = r.x;
        } else if (x2 >= r.x + r.w) nx = r.x + r.w - m.outerWidth() - 1;
        if (y1 < r.y) {
            ny = r.y;
        } else if (y2 >= r.y + r.h) ny = r.y + r.h - m.entry_height - 1;
        ny = ny - m.top_width - m.selected * m.entry_height;
        m.moveMenus(nx, ny);
    }

    /// check_key: the next entry after the selected one whose text starts
    /// with `ch` (any case), wrapping around once.
    fn checkKey(m: *Menu, ch_: u8) i32 {
        const ch = std.ascii.toUpper(ch_);
        var s: i32 = if (m.selected >= 0) m.selected + 1 else 0;
        while (true) {
            var i = s;
            while (i < m.count()) : (i += 1) {
                const t = m.entry(i).text;
                if (ch == std.ascii.toUpper(if (t.len > 0) t[0] else 0)) return i;
            }
            if (s == 0) return -1;
            s = 0;
        }
    }

    /// getEntryAt for y relative to the entry area.
    fn entryAt(m: *const Menu, y: i32) i32 {
        if (y < 0) return -1;
        return @divTrunc(y, m.entry_height);
    }

    /// getScrollAmount.
    fn scrollAmount(m: *Menu) Point {
        const ctx = m.ctx;
        const step = scrollParams(ctx.prefs.scroll_speed).steps;
        const x1 = m.frame_x;
        const y1 = m.frame_y;
        const x2 = m.frame_x + m.outerWidth();
        const y2 = m.frame_y + m.outerHeight();
        const r = ctx.hooks.head_for_pointer(ctx.hooks.ctx);
        const p = ctx.hooks.pointer(ctx.hooks.ctx);
        var h: i32 = 0;
        var v: i32 = 0;
        if (p.x <= r.x + 1 and x1 < r.x) {
            h = @min(step, @as(i32, @intCast(@abs(x1))));
        } else if (p.x >= r.x + r.w - 2 and x2 > r.x + r.w - 1) {
            h = @min(step, @as(i32, @intCast(@abs(x2 - r.x - r.w - 1))));
            if (h == 0) h = 1;
            h = -h;
        }
        if (p.y <= r.y + 1 and y1 < r.y) {
            v = @min(step, @as(i32, @intCast(@abs(y1))));
        } else if (p.y >= r.y + r.h - 2 and y2 > r.y + r.h - 1) {
            v = -@min(step, @as(i32, @intCast(@abs(y2 - r.y - r.h - 2))));
        }
        return .{ .x = h, .y = v };
    }

    /// isPointNearBorder.
    fn pointNearBorder(m: *Menu, x: i32, y: i32) bool {
        const x1 = m.frame_x;
        const y1 = m.frame_y;
        const x2 = m.frame_x + m.outerWidth();
        const y2 = m.frame_y + m.outerHeight();
        const r = m.ctx.hooks.head_for_point(m.ctx.hooks.ctx, x, y);
        if (x >= x1 and x <= x2 and (y < r.y + scroll_border or y >= r.y + r.h - scroll_border)) return true;
        if (y >= y1 and y <= y2 and (x < r.x + scroll_border or x >= r.x + r.w - scroll_border)) return true;
        return false;
    }

    fn armScrollTimer(m: *Menu, drag: bool) void {
        const ctx = m.ctx;
        if (ctx.scroll_timer) |t| t.menu.timer = false;
        ctx.scroll_timer = .{ .menu = m, .drag = drag };
        m.timer = true;
        ctx.hooks.arm_timer(ctx.hooks.ctx, .scroll, scrollParams(ctx.prefs.scroll_speed).delay);
    }

    /// WMDeleteTimerHandler(menu->timer).
    fn stopTimer(m: *Menu) void {
        if (!m.timer) return;
        m.timer = false;
        const ctx = m.ctx;
        if (ctx.scroll_timer) |t| if (t.menu == m) {
            ctx.scroll_timer = null;
            ctx.hooks.cancel_timer(ctx.hooks.ctx, .scroll);
        };
    }

    /// The menu under the pointer and the pointer relative to its entry
    /// area (findMenu).
    fn find(ctx: *Context) ?struct { menu: *Menu, x: i32, y: i32 } {
        const p = ctx.hooks.pointer(ctx.hooks.ctx);
        const m = ctx.hooks.menu_at(ctx.hooks.ctx, p.x, p.y) orelse return null;
        const bw = ctx.style.border_width;
        return .{ .menu = m, .x = p.x - m.frame_x - bw, .y = p.y - m.frame_y - bw - m.top_width };
    }

    /// dragScrollMenuCallback.
    fn dragScroll(m: *Menu) void {
        m.timer = false;
        const parent = m.parentMenu();
        const a = m.scrollAmount();
        if (a.x != 0 or a.y != 0) {
            parent.move(parent.frame_x + a.x, parent.frame_y + a.y, 1);
            var new_sel: i32 = 0;
            if (find(m.ctx)) |f| {
                new_sel = m.entryAt(f.y);
                m.selectEntry(new_sel);
            } else {
                if (m.selected >= 0 and m.entry(m.selected).cascade < 0) m.selectEntry(-1);
                new_sel = 0;
            }
            if (new_sel >= 0) m.armScrollTimer(true);
        } else {
            if (find(m.ctx)) |f| m.selectEntry(m.entryAt(f.y));
        }
    }

    /// scrollMenuCallback.
    fn scrollCallback(m: *Menu) void {
        m.timer = false;
        const parent = m.parentMenu();
        const a = m.scrollAmount();
        if (a.x != 0 or a.y != 0) {
            parent.move(parent.frame_x + a.x, parent.frame_y + a.y, 1);
            m.armScrollTimer(false);
        }
    }

    // ---- title bar ----

    /// changeMenuLevels.
    fn changeLevels(m: *Menu, lower: bool) void {
        const hooks = &m.ctx.hooks;
        hooks.set_level(hooks.ctx, m, lower);
        if (lower) hooks.lower(hooks.ctx, m) else hooks.raise(hooks.ctx, m);
        m.lowered = lower;
        for (m.cascades.items) |slot| if (slot) |c| {
            if (!c.buttoned and c.lowered != lower) c.changeLevels(lower);
        };
    }

    /// menuTitleDoubleClick.
    pub fn titleDoubleClick(m: *Menu, mod_held: bool) void {
        if (mod_held) {
            m.changeLevels(!m.lowered);
        } else {
            m.shaded = !m.shaded;
            m.changed();
        }
    }

    /// menuCloseClick.
    pub fn closeClick(m: *Menu) void {
        if (m.parent) |p| {
            for (p.cascades.items, 0..) |slot, i| {
                if (slot == m.brother) {
                    p.cascades.items[i] = m;
                    m.parent = p;
                    break;
                }
            }
        }
        m.unmap();
    }

    /// The part of the frame a point (relative to the outer corner) is in.
    pub fn partAt(m: *const Menu, x: i32, y: i32) enum { title, close_button, entries, border } {
        const bw = m.ctx.style.border_width;
        const cx = x - bw;
        const cy = y - bw;
        if (cx < 0 or cy < 0 or cx >= m.width or cy >= m.coreHeight()) return .border;
        if (cy < m.top_width) {
            if (m.closeButtonShown() and cx >= m.width - m.top_width + 1) return .close_button;
            return .title;
        }
        return .entries;
    }
};

// ---- painting ----

/// The pixel X draws for a 16-bit colour on a 24-bit TrueColor screen.
fn pixel(col: defaults.Color) Color {
    return Color.rgb(@intCast(col.red >> 8), @intCast(col.green >> 8), @intCast(col.blue >> 8));
}

fn fontColor(col: defaults.Color) font.Color {
    return .{ .red = col.red, .green = col.green, .blue = col.blue };
}

/// Drawing into one X window of the menu: a clip rectangle on the canvas
/// and the window's origin.
const Win = struct {
    gpa: Allocator,
    cv: font.Canvas,
    ox: i32,
    oy: i32,
    /// Clip, in canvas coordinates.
    cx0: i32,
    cy0: i32,
    cx1: i32,
    cy1: i32,

    fn sub(w: Win, x: i32, y: i32, width: i32, height: i32) Win {
        return .{
            .gpa = w.gpa,
            .cv = w.cv,
            .ox = w.ox + x,
            .oy = w.oy + y,
            .cx0 = @max(w.cx0, w.ox + x),
            .cy0 = @max(w.cy0, w.oy + y),
            .cx1 = @min(w.cx1, w.ox + x + width),
            .cy1 = @min(w.cy1, w.oy + y + height),
        };
    }

    fn put(w: Win, x: i32, y: i32, col: Color) void {
        const ax = w.ox + x;
        const ay = w.oy + y;
        if (ax < w.cx0 or ay < w.cy0 or ax >= w.cx1 or ay >= w.cy1) return;
        const o = (@as(usize, @intCast(ay)) * w.cv.width + @as(usize, @intCast(ax))) * 4;
        w.cv.pixels[o..][0..4].* = .{ col.red, col.green, col.blue, 0xff };
    }

    fn fill(w: Win, x: i32, y: i32, width: i32, height: i32, col: Color) void {
        var py = y;
        while (py < y + height) : (py += 1) {
            var px = x;
            while (px < x + width) : (px += 1) w.put(px, py, col);
        }
    }

    /// XDrawLine with a zero-width GC and CapButt (miZeroLine with the
    /// server's default octant bias).
    fn line(w: Win, x1_: i32, y1_: i32, x2: i32, y2: i32, col: Color) void {
        var x1 = x1_;
        var y1 = y1_;
        var adx = x2 - x1;
        var ady = y2 - y1;
        var sx: i32 = 1;
        var sy: i32 = 1;
        var octant: u5 = 0;
        if (adx < 0) {
            adx = -adx;
            sx = -1;
            octant |= 2; // XDECREASING
        }
        if (ady < 0) {
            ady = -ady;
            sy = -1;
            octant |= 4; // YDECREASING
        }
        // DEFAULTZEROLINEBIAS: OCTANT2 | OCTANT3 | OCTANT4 | OCTANT5.
        const bias: u32 = (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4);
        if (adx > ady) {
            const e1 = ady << 1;
            const e2 = e1 - (adx << 1);
            var e = e1 - adx;
            e -= @intCast((bias >> octant) & 1);
            var len = adx;
            while (len > 0) : (len -= 1) {
                w.put(x1, y1, col);
                if (e >= 0) {
                    y1 += sy;
                    e += e2;
                } else e += e1;
                x1 += sx;
            }
        } else {
            octant |= 1; // YMAJOR
            const e1 = adx << 1;
            const e2 = e1 - (ady << 1);
            var e = e1 - ady;
            e -= @intCast((bias >> octant) & 1);
            var len = ady;
            while (len > 0) : (len -= 1) {
                w.put(x1, y1, col);
                if (e >= 0) {
                    x1 += sx;
                    e += e2;
                } else e += e1;
                y1 += sy;
            }
        }
        w.put(x2, y2, col);
    }

    fn image(w: Win, img: *const raster.Image, x: i32, y: i32) void {
        var py: i32 = 0;
        const iw: i32 = @intCast(img.width);
        const ih: i32 = @intCast(img.height);
        const ch: usize = img.channels();
        while (py < ih) : (py += 1) {
            var px: i32 = 0;
            while (px < iw) : (px += 1) {
                const o = (@as(usize, @intCast(py)) * img.width + @as(usize, @intCast(px))) * ch;
                w.put(x + px, y + py, Color.rgb(img.data[o], img.data[o + 1], img.data[o + 2]));
            }
        }
    }

    /// An antialiased line between logical points of the window, drawn at
    /// device pixels; for scaled chrome only (`cv.log` is set).
    fn stroke(w: Win, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, col: Color) void {
        if (w.cx1 <= w.cx0 or w.cy1 <= w.cy0) return;
        const ox: f32 = @floatFromInt(w.ox);
        const oy: f32 = @floatFromInt(w.oy);
        w.cv.clipped(w.cx0, w.cy0, w.cx1, w.cy1).line(ox + x0, oy + y0, ox + x1, oy + y1, width, .round, .{ .r = col.red, .g = col.green, .b = col.blue });
    }

    /// An antialiased filled triangle with corners at logical points of
    /// the window, drawn at device pixels.
    fn triangle(w: Win, p: [3][2]f32, col: Color) void {
        if (w.cx1 <= w.cx0 or w.cy1 <= w.cy0) return;
        const ox: f32 = @floatFromInt(w.ox);
        const oy: f32 = @floatFromInt(w.oy);
        var q = p;
        for (&q) |*v| v.* = .{ v[0] + ox, v[1] + oy };
        w.cv.clipped(w.cx0, w.cy0, w.cx1, w.cy1).triangle(q, .{ .r = col.red, .g = col.green, .b = col.blue });
    }

    fn text(w: Win, fnt: *font.WMFont, col: defaults.Color, x: i32, y: i32, s: []const u8) void {
        // The glyphs are clipped like the X window clips them.
        if (w.cx1 <= w.cx0 or w.cy1 <= w.cy0) return;
        fnt.drawString(w.cv.clipped(w.cx0, w.cy0, w.cx1, w.cy1), fontColor(col), w.ox + x, w.oy + y, s) catch return;
    }
};

/// Paints the whole menu frame (border included) into `cv`, which is
/// outerWidth() x outerHeight().
pub fn render(m: *Menu, cv: font.Canvas) void {
    const s = &m.ctx.style;
    const bw = s.border_width;
    const all: Win = .{ .gpa = m.ctx.gpa, .cv = cv, .ox = 0, .oy = 0, .cx0 = 0, .cy0 = 0, .cx1 = @intCast(cv.width), .cy1 = @intCast(cv.height) };
    all.fill(0, 0, @intCast(cv.width), @intCast(cv.height), pixel(s.border_color));
    const core = all.sub(bw, bw, m.width, m.coreHeight());
    if (m.titled) paintTitle(m, core);
    if (!m.shaded) paintEntries(m, core.sub(0, m.top_width, m.width, m.count() * m.entry_height - 1));
}

/// The title bar background images of a textured title (framewin.c's
/// renderTexture): the title part and the close button part.
const TitleBacks = struct {
    title: ?*raster.Image = null,
    button: ?*raster.Image = null,

    fn deinit(b: TitleBacks) void {
        if (b.title) |i| i.release();
        if (b.button) |i| i.release();
    }
};

fn titleBacks(m: *Menu, button: bool) TitleBacks {
    var b: TitleBacks = .{};
    const tex = m.ctx.style.title_texture;
    const width: u32 = @intCast(m.width + 1);
    const bs: u32 = @intCast(m.top_width);
    const img = tex.render(m.ctx.gpa, width, bs, .flat) catch return b;
    defer img.release();
    var w = img.width;
    if (button and m.ctx.style.title_style == .new) {
        b.button = raster.getSubImage(img, width - bs, 0, bs, bs) catch null;
        if (b.button) |r| {
            raster.bevelImage(r, .raised2);
            w -= r.width;
        }
    }
    b.title = (if (w != width) raster.getSubImage(img, 0, 0, w, img.height) else raster.cloneImage(img)) catch null;
    if (b.title) |t| raster.bevelImage(t, .raised2);
    return b;
}

fn paintTitle(m: *Menu, core: Win) void {
    const s = &m.ctx.style;
    const tex = s.title_texture;
    const button = m.closeButtonShown();
    const bsize = m.top_width;
    const tw = m.width + 1 - (if (button) bsize else 0);
    const th = m.top_width;
    const tb = core.sub(0, 0, tw, th);
    var backs: TitleBacks = .{};
    defer backs.deinit();
    if (!tex.isSolid()) backs = titleBacks(m, button);

    tb.fill(0, 0, tw, th, tex.normal);
    if (backs.title) |img| tb.image(img, 0, 0);
    if (tex.isSolid()) {
        const pw: u32 = @intCast(@max(tw, 0));
        // wDrawBevel draws on the whole title bar window.
        var tmp = scratchBevel(m.ctx.gpa, tex, pw, @intCast(th), s.title_style);
        defer tmp.deinit();
        tmp.blitTo(tb);
    }

    // The title: ShrinkString'd, left justified, drawn through a w+2
    // buffer filled with the background.
    if (m.title) |title_full| blk: {
        const fnt = s.title_font;
        const lofs = 6;
        const rofs = 6;
        const title = font.shrinkString(m.ctx.gpa, fnt, title_full, tw - lofs - rofs) catch break :blk;
        defer m.ctx.gpa.free(title);
        const w = fnt.widthOfString(title) catch break :blk;
        const x: i32 = lofs;
        var y: i32 = s.title_clearance + titlebar_extend_space;
        const h: i32 = @intCast(fnt.height);
        if (y * 2 + h > s.title_max_height) y = @divTrunc(s.title_max_height - h, 2);
        if (y * 2 + h < s.title_min_height) y = @divTrunc(s.title_min_height - h, 2);
        const buf = tb.sub(x - 1, y, w + 2, h);
        buf.fill(0, 0, w + 2, h, tex.normal);
        if (backs.title) |img| buf.image(img, -(x - 1), -y);
        buf.text(fnt, s.title_color, 1, 0, title);
    }

    if (button) paintCloseButton(m, core.sub(m.width - bsize + 1, 0, bsize, bsize), backs.button);
}

/// A solid texture's wDrawBevel on a width x height window, kept to copy
/// through a clip.
const Scratch = struct {
    gpa: Allocator,
    buf: []u8,
    w: u32,
    h: u32,

    fn deinit(sc: *Scratch) void {
        sc.gpa.free(sc.buf);
    }

    /// Copies the drawn (opaque) pixels.
    fn blitTo(sc: *const Scratch, win: Win) void {
        var y: i32 = 0;
        while (y < sc.h) : (y += 1) {
            var x: i32 = 0;
            while (x < sc.w) : (x += 1) {
                const o = (@as(usize, @intCast(y)) * sc.w + @as(usize, @intCast(x))) * 4;
                if (sc.buf[o + 3] != 0) win.put(x, y, Color.rgb(sc.buf[o], sc.buf[o + 1], sc.buf[o + 2]));
            }
        }
    }
};

fn scratchBevel(gpa: Allocator, tex: *const texture.Texture, w: u32, h: u32, style: texture.TitleStyle) Scratch {
    const buf = gpa.alloc(u8, @as(usize, w) * h * 4) catch return .{ .gpa = gpa, .buf = &.{}, .w = 0, .h = 0 };
    @memset(buf, 0);
    tex.drawBevel(buf, w, h, 0, 0, w, h, .raised, style);
    return .{ .gpa = gpa, .buf = buf, .w = w, .h = h };
}

/// paintButton for the close button (TS_NEW).
fn paintCloseButton(m: *Menu, win: Win, back: ?*raster.Image) void {
    const s = &m.ctx.style;
    const tex = s.title_texture;
    const image = s.close_button;
    const bw = m.top_width;
    const bh = m.top_width;
    const iw: i32 = @intCast(image.width());
    const ih: i32 = @intCast(image.height());
    const pushed = m.close_pushed;
    const white = Color.rgb(0xff, 0xff, 0xff);
    const black = Color.rgb(0, 0, 0);
    var width = iw;
    var left: i32 = 0;
    var d: i32 = 0;
    if (pushed) {
        if (iw >= ih * 2) {
            width = @divTrunc(iw, 2);
            left = @divTrunc(iw, 2);
        }
        win.fill(0, 0, bw - 1, bh - 1, white);
        win.fill(0, 0, bw, 1, black);
        win.fill(0, bh - 1, bw, 1, black);
        win.fill(0, 0, 1, bh, black);
        win.fill(bw - 1, 0, 1, bh, black);
        d = 1;
    } else {
        if (iw >= ih * 2) width = @divTrunc(iw, 2);
        win.fill(0, 0, bw, bh, tex.normal);
        if (back) |img| win.image(img, 0, 0);
        if (tex.isSolid()) {
            var tmp = scratchBevel(m.ctx.gpa, tex, @intCast(bw), @intCast(bh), s.title_style);
            defer tmp.deinit();
            tmp.blitTo(win);
        }
    }
    const x = @divTrunc(bw - width, 2) + d;
    const y = @divTrunc(bh - ih, 2) + d;
    const ink = if (pushed) black else pixel(s.title_color);
    const strokes = if (win.cv.log != null) image.strokes else null;
    if (strokes) |ls| {
        const ox: f32 = @floatFromInt(x - left);
        const oy: f32 = @floatFromInt(y);
        for (ls) |l| win.stroke(ox + l[0], oy + l[1], ox + l[2], oy + l[3], l[4], ink);
    } else {
        var py: i32 = 0;
        while (py < bh) : (py += 1) {
            const my = py - y;
            if (my < 0 or my >= ih) continue;
            var px: i32 = 0;
            while (px < bw) : (px += 1) {
                const mx = px - (x - left);
                if (mx < 0 or mx >= iw) continue;
                if (image.mask[@intCast(my * iw + mx)]) win.put(px, py, ink);
            }
        }
    }
}

const FrameType = enum { normal, top, bottom, none };

fn paintEntries(m: *Menu, win: Win) void {
    const s = &m.ctx.style;
    const tex = s.item_texture;
    const w = m.width;
    const n = m.count();
    // The window background: the item colour, or the rendered texture
    // (one entry high and tiled, or the whole menu for MenuStyle
    // singletexture).
    var tile: ?*raster.Image = null;
    defer if (tile) |t| t.release();
    if (!tex.isSolid() and w > 0 and m.entry_height > 0) {
        if (s.menu_style == .normal) {
            tile = tex.render(m.ctx.gpa, @intCast(w), @intCast(m.entry_height), .menu_entry) catch null;
        } else {
            tile = tex.render(m.ctx.gpa, @intCast(w), @intCast(n * m.entry_height - 1 + 1), .menu_entry) catch null;
            if (tile) |img| if (s.menu_style == .single_texture) {
                const light = Color{ .red = 80, .green = 80, .blue = 80, .alpha = 0 };
                const dark = Color{ .red = 0, .green = 0, .blue = 0, .alpha = 255 };
                const mid = Color{ .red = 40, .green = 40, .blue = 40, .alpha = 0 };
                var i: i32 = 1;
                while (i < n) : (i += 1) {
                    const ly = i * m.entry_height;
                    raster.operateLine(img, .subtract, 0, ly - 2, w - 1, ly - 2, mid);
                    raster.drawLine(img, 0, ly - 1, w - 1, ly - 1, dark);
                    raster.operateLine(img, .add, 0, ly, w - 1, ly, light);
                }
            };
        }
    }
    win.fill(0, 0, w, n * m.entry_height, tex.normal);
    if (tile) |img| {
        var ty: i32 = 0;
        while (ty < n * m.entry_height) : (ty += @intCast(img.height)) win.image(img, 0, ty);
    }
    var i: i32 = 0;
    while (i < n) : (i += 1) paintEntry(m, win, i, i == m.selected);
}

/// drawFrame.
fn drawFrame(m: *Menu, win: Win, y: i32, w: i32, h: i32, t: FrameType) void {
    const aux = &m.ctx.style.aux_texture;
    win.line(w - 1, y, w - 1, y + h - 1, aux.dim);
    if (t != .top and t != .none) win.line(1, y + h - 2, w - 1, y + h - 2, aux.dim);
    win.line(0, y, 0, y + h - 1, aux.light);
    if (t != .bottom and t != .none) win.line(0, y, w - 1, y, aux.light);
    if (t != .top and t != .none) win.line(0, y + h - 1, w - 1, y + h - 1, aux.dark);
}

/// paintEntry, on a window already painted with its background.
fn paintEntry(m: *Menu, win: Win, index: i32, selected: bool) void {
    const s = &m.ctx.style;
    const e = m.entry(index);
    const h = m.entry_height;
    const w = m.width;
    const y = index * h;
    const solid = s.item_texture.isSolid();
    const t: FrameType = if (s.menu_style == .flat and m.count() > 1)
        (if (index == 0) .top else if (index == m.count() - 1) .bottom else .none)
    else
        .normal;

    if (selected) {
        win.fill(1, y + 1, w - 2, h - 3, pixel(s.highlight_color));
        if (solid) drawFrame(m, win, y, w, h, t);
    } else if (solid) {
        win.fill(0, y + 1, w - 1, h - 3, s.item_texture.normal);
        drawFrame(m, win, y, w, h, t);
    }

    const color = if (selected)
        (if (e.enabled) s.highlight_text_color else s.disabled_color)
    else if (!e.enabled) s.disabled_color else s.text_color;

    var x: i32 = 5;
    if (e.indicator) x += indicator_space + 2;
    win.text(s.entry_font, color, x, 3 + y + s.text_clearance, e.text);

    if (e.cascade >= 0) {
        // A solid arrow in the entry's text colour.
        const ax: f32 = @floatFromInt(w - 12);
        const ay = @as(f32, @floatFromInt(y)) + @as(f32, @floatFromInt(h - 1)) / 2;
        win.triangle(.{ .{ ax, ay - 4 }, .{ ax, ay + 4 }, .{ ax + 5, ay } }, pixel(color));
    }

    if (e.indicator and e.indicator_on) if (e.indicator_type.bitmap()) |bm| {
        const iw: i32 = @intCast(bm.width);
        const ih: i32 = @intCast(bm.height);
        const iy = y + @divTrunc(h - ih, 2);
        const ink = pixel(if (!e.enabled) s.disabled_color else if (selected) s.highlight_text_color else s.text_color);
        const strokes = if (win.cv.log != null) e.indicator_type.strokes() else null;
        if (strokes) |ls| {
            const fy: f32 = @floatFromInt(iy);
            for (ls) |l| win.stroke(5 + l[0], fy + l[1], 5 + l[2], fy + l[3], l[4], ink);
        } else {
            var py: i32 = 0;
            while (py < ih) : (py += 1) {
                var px: i32 = 0;
                while (px < iw) : (px += 1) {
                    if (bm.bit(@intCast(px), @intCast(py))) win.put(5 + px, iy + py, ink);
                }
            }
        }
    };

    if (e.rtext) |r| if (e.cascade < 0) {
        const tw = s.entry_font.widthOfString(r) catch 0;
        win.text(s.entry_font, color, w - 6 - tw, y + 3 + s.text_clearance, r);
    };
}

// ---- the modal loops, as state machines ----

const ShiftMask: u32 = 1 << 0;
const ControlMask: u32 = 1 << 2;
/// MOD_MASK: ModifierKey (Mod1).
const MOD_MASK: u32 = 1 << 3;

/// A button press, in X terms (buttons 1 to 3, the modifier state, root
/// coordinates).
pub const Press = struct {
    button: u32,
    state: u32 = 0,
    x: i32,
    y: i32,
    /// event->xany.send_event: the press was forwarded by the window
    /// manager (the menu closes when the button is released).
    synthetic: bool = false,
    /// The press belongs to the menu's frame window (the root menu hack
    /// in executeButtonAction): it goes to menuMouseDown wherever it is.
    on_frame: bool = false,
    double_click: bool = false,
};

/// menuMouseDown's loop state.
pub const Tracker = struct {
    /// desc->parent: the menu the press went to.
    desc: *Menu,
    menu: ?*Menu,
    smenu: ?*Menu,
    button: u32,
    close_on_exit: bool,
    delayed_select: bool = false,
    /// d_data: the select delay timer is armed, for which menu, and
    /// whether it carries the delayed_select flag.
    delay_armed: bool = false,
    delay_menu: ?*Menu = null,
    delay_flag: bool = false,
    prevx: i32,
    prevy: i32,
    old_x: i32 = 0,
    old_y: i32 = 0,
    /// After the forwarded window menu press of the window list, this
    /// switch menu loses its selection.
    then_deselect: ?*Menu = null,
};

/// menuTitleMouseDown's loop state.
pub const TitleGrab = struct {
    menu: *Menu,
    button: u32,
    x: i32,
    y: i32,
    dx: i32,
    dy: i32,
    started: bool = false,
};

/// framewin.c buttonMouseDown on a menu's close button.
pub const CloseGrab = struct { menu: *Menu, button: u32 };

/// wMenuScroll's loop state.
pub const Scroll = struct {
    menu: *Menu,
    omenu: *Menu,
    jump_back: bool,
    old_x: i32,
    old_y: i32,
    /// A press arrived; whether it was on omenu's title. Checked once the
    /// press's own grab ends.
    press_on_title: ?bool = null,
};

/// keyboardMenu's recursion, as a stack.
pub const KeyNav = struct {
    levels: [32]Level = undefined,
    depth: usize = 0,

    const Level = struct { menu: *Menu, old_x: i32, old_y: i32 };

    /// keyboardMenu's start: grabs the keyboard and brings the menu onto
    /// the head.
    pub fn start(m: *Menu) void {
        const ctx = m.ctx;
        const r = ctx.hooks.head_for_pointer(ctx.hooks.ctx);
        const old_x = m.frame_x;
        const old_y = m.frame_y;
        var nx = old_x;
        var ny = old_y;
        if (m.frame_y + m.top_width >= r.y + r.h) ny = r.y + r.h - m.top_width;
        if (m.frame_x + m.outerWidth() >= r.x + r.w) nx = r.x + r.w - m.outerWidth() - 1;
        m.moveMenus(nx, ny);
        if (ctx.keynav == null) ctx.keynav = .{};
        const kn = &ctx.keynav.?;
        if (kn.depth == kn.levels.len) return;
        kn.levels[kn.depth] = .{ .menu = m, .old_x = old_x, .old_y = old_y };
        kn.depth += 1;
    }
};

pub const keysym = struct {
    pub const Escape = 0xff1b;
    pub const Home = 0xff50;
    pub const Left = 0xff51;
    pub const Up = 0xff52;
    pub const Right = 0xff53;
    pub const Down = 0xff54;
    pub const End = 0xff57;
    pub const Return = 0xff0d;
    pub const KP_Enter = 0xff8d;
    pub const KP_Home = 0xff95;
    pub const KP_Left = 0xff96;
    pub const KP_Up = 0xff97;
    pub const KP_Right = 0xff98;
    pub const KP_Down = 0xff99;
    pub const KP_End = 0xff9c;
};

/// Hooks for the parts of menuMouseDown that reach outside menus.
pub const TrackHooks = struct {
    /// The window list got a Button3 press on an entry: open its window
    /// menu (OpenWindowMenu2) and return it, so the press goes on to it.
    switch_menu_button3: ?*const fn (ctx: *anyopaque, menu: *Menu, entry: *Entry, x: i32, y: i32) ?*Menu = null,
    /// Control-click on an editable entry (renames the workspace).
    edit_entry: ?*const fn (ctx: *anyopaque, menu: *Menu, entry_no: i32) void = null,
};

pub var track_hooks: TrackHooks = .{};

fn hk(ctx: *Context) *const Hooks {
    return &ctx.hooks;
}

/// A press on a mapped menu: the title bar, close button or entries.
pub fn press(ctx: *Context, m: *Menu, p: Press) void {
    if (ctx.keynav != null) keyNavFinish(ctx, 1);
    if (p.on_frame) return track(ctx, m, p);
    switch (m.partAt(p.x - m.frame_x, p.y - m.frame_y)) {
        .title => if (p.double_click) m.titleDoubleClick(p.state & MOD_MASK != 0) else titleMouseDown(ctx, m, p),
        // Menus have no double-click action on the close button.
        .close_button => if (!p.double_click) {
            m.close_pushed = true;
            m.changed();
            ctx.close_grab = .{ .menu = m, .button = p.button };
        },
        .entries, .border => track(ctx, m, p),
    }
}

fn armDelay(ctx: *Context, t: *Tracker, m: *Menu, flag: bool, ms: u32) void {
    t.delay_armed = true;
    t.delay_menu = m;
    t.delay_flag = flag;
    hk(ctx).arm_timer(hk(ctx).ctx, .select_delay, ms);
}

fn cancelDelay(ctx: *Context, t: *Tracker) void {
    if (!t.delay_armed) return;
    t.delay_armed = false;
    hk(ctx).cancel_timer(hk(ctx).ctx, .select_delay);
}

/// menuMouseDown: starts tracking the pointer over the menus.
pub fn track(ctx: *Context, desc: *Menu, p: Press) void {
    var t: Tracker = .{
        .desc = desc,
        .menu = desc,
        .smenu = null,
        .button = p.button,
        .close_on_exit = p.synthetic or desc.is_brother,
        .prevx = p.x,
        .prevy = p.y,
    };
    if (!ctx.prefs.wrap_menus) {
        const s = desc.parentMenu();
        t.old_x = s.frame_x;
        t.old_y = s.frame_y;
    } else if (p.on_frame) {
        t.delayed_select = true;
        armDelay(ctx, &t, desc, true, ctx.prefs.dblclick_time);
    }
    hk(ctx).raise(hk(ctx).ctx, desc);

    var y: i32 = -1;
    if (Menu.find(ctx)) |f| {
        t.smenu = f.menu;
        t.menu = f.menu;
        y = f.y;
    }
    const menu = t.menu.?;
    const entry_no = menu.entryAt(y);
    if (entry_no >= 0 and entry_no < menu.count()) {
        const e = menu.entry(entry_no);
        if (!t.close_on_exit and p.state & ControlMask != 0 and t.smenu != null and e.editable) {
            if (track_hooks.edit_entry) |f| f(hk(ctx).ctx, menu, entry_no);
            return byebye(ctx, &t);
        } else if (p.state & ControlMask != 0) {
            return byebye(ctx, &t);
        }
        if (e.enabled and e.cascade >= 0 and menu.cascades.items.len > 0) {
            if (menu.cascadeOf(e)) |sub| {
                if (sub.mapped and !sub.buttoned and menu.selected != entry_no) sub.unmap();
                if (!sub.mapped and !t.delayed_select) {
                    menu.selectEntry(entry_no);
                } else if (!sub.buttoned) menu.selectEntry(-1);
            }
        } else if (!t.delayed_select) {
            if (p.button == 3 and track_hooks.switch_menu_button3 != null) {
                menu.selectEntry(entry_no);
                if (track_hooks.switch_menu_button3.?(hk(ctx).ctx, menu, e, p.x, p.y)) |wm| {
                    // The window menu takes the press; this menu loses
                    // its selection once that is over.
                    byebye(ctx, &t);
                    var fwd = p;
                    fwd.synthetic = true;
                    fwd.on_frame = false;
                    track(ctx, wm, fwd);
                    if (ctx.tracker) |*nt| nt.then_deselect = menu else menu.selectEntry(-1);
                    return;
                }
            } else menu.selectEntry(entry_no);
        }
        if (!ctx.prefs.wrap_menus and !ctx.prefs.scrollable_menus) {
            if (!menu.timer) menu.dragScroll();
        }
    }
    ctx.tracker = t;
}

/// byebye: the timers go.
fn byebye(ctx: *Context, t: *Tracker) void {
    if (t.menu) |m| m.stopTimer();
    cancelDelay(ctx, t);
}

fn trackMotion(ctx: *Context, t: *Tracker, rx: i32, ry: i32) void {
    const found = Menu.find(ctx);
    const smenu: ?*Menu = if (found) |f| f.menu else null;
    t.smenu = smenu;
    if (smenu == null) {
        if (!t.delayed_select) cancelDelay(ctx, t);
        if (t.menu == null or (t.menu.?.selected >= 0 and t.menu.?.entry(t.menu.?.selected).cascade >= 0)) {
            t.prevx = rx;
            t.prevy = ry;
            return;
        }
        t.menu.?.selectEntry(-1);
        t.menu = null;
        t.prevx = rx;
        t.prevy = ry;
        return;
    } else if (t.menu != null and t.menu != smenu and (t.menu.?.selected < 0 or t.menu.?.entry(t.menu.?.selected).cascade < 0)) {
        t.menu.?.selectEntry(-1);
        if (!t.delayed_select) cancelDelay(ctx, t);
    } else if (!t.delayed_select) if (t.menu) |menu| {
        // Hysteresis: moving sideways towards an open submenu delays the
        // selection.
        const dx = @abs(t.prevx - rx);
        var to_sub = false;
        if (dx > 0 and menu.selected >= 0 and (ctx.prefs.align_menus or ry >= t.prevy)) {
            if (menu.cascadeOf(menu.entry(menu.selected))) |c| {
                if (c.frame_x > menu.frame_x) {
                    if (t.prevx < rx) to_sub = true;
                } else if (t.prevx > rx) to_sub = true;
            }
        }
        if (menu != smenu) {
            cancelDelay(ctx, t);
        } else if (to_sub) {
            cancelDelay(ctx, t);
            armDelay(ctx, t, menu, false, select_delay);
            t.prevx = rx;
            t.prevy = ry;
            return;
        } else cancelDelay(ctx, t);
    };
    t.prevx = rx;
    t.prevy = ry;
    const s = smenu.?;
    if (t.menu != smenu) {
        if (t.menu) |old| old.stopTimer();
        s.dragScroll();
    }
    t.menu = s;
    if (!s.timer) s.dragScroll();
    if (!t.delayed_select) {
        // The menus may have moved: look again.
        const f = Menu.find(ctx);
        const y = if (f) |ff| (if (ff.menu == s) ff.y else found.?.y) else found.?.y;
        const entry_no = s.entryAt(y);
        if (entry_no >= 0 and entry_no < s.count()) {
            const e = s.entry(entry_no);
            if (e.enabled and e.cascade >= 0) if (s.cascadeOf(e)) |sub| {
                if (sub.mapped and !sub.buttoned and s.selected != entry_no) sub.unmap();
            };
        }
        s.selectEntry(entry_no);
    }
}

fn trackRelease(ctx: *Context, t: Tracker) void {
    if (t.menu) |m| m.stopTimer();
    var tt = t;
    cancelDelay(ctx, &tt);
    if (t.menu) |menu| if (menu.selected >= 0) {
        const e = menu.entry(menu.selected);
        if (e.callback != null and e.enabled and e.cascade < 0) {
            if (!menu.buttoned and (!menu.app_menu or menu.parent != null)) {
                menu.closeCascade();
            } else menu.selectEntry(-1);
            e.callback.?(menu, e);
        } else if (e.callback != null and e.cascade < 0) {
            menu.selectEntry(-1);
        } else if (menu.cascadeOf(e)) |c| {
            if (c.is_brother) menu.selectEntry(-1);
        }
    };
    if (t.desc.is_brother or t.close_on_exit or t.smenu == null) t.desc.closeCascade();
    t.desc.closeBrotherCascadesOf();
    if (!ctx.prefs.wrap_menus) t.desc.parentMenu().move(t.old_x, t.old_y, 1);
    if (t.then_deselect) |m| m.selectEntry(-1);
}

/// menuTitleMouseDown: raises or lowers, tears the menu off, and starts
/// dragging it.
fn titleMouseDown(ctx: *Context, m: *Menu, p: Press) void {
    if (m.is_brother) return;
    if (p.button != 1 and p.button != 2) return;
    const lower = p.state & MOD_MASK != 0;
    const h_ = hk(ctx);
    if (lower) h_.lower(h_.ctx, m) else h_.raise(h_.ctx, m);
    var tmp = m;
    while (tmp.selected >= 0 and tmp.cascades.items.len > 0) {
        const c = tmp.cascadeOf(tmp.entry(tmp.selected)) orelse break;
        if (!c.mapped) break;
        if (lower) h_.lower(h_.ctx, c) else h_.raise(h_.ctx, c);
        tmp = c;
    }
    if (!m.buttoned and !m.is_brother and (!m.app_menu or m.parent != null)) {
        m.buttoned = true;
        m.changed();
        if (m.parent) |par| {
            par.selectEntry(-1);
            for (par.cascades.items, 0..) |slot, i| {
                if (slot == m) {
                    par.cascades.items[i] = m.brother;
                    break;
                }
            }
        }
    }
    ctx.title_grab = .{ .menu = m, .button = p.button, .x = m.frame_x, .y = m.frame_y, .dx = p.x, .dy = p.y };
}

/// Pointer motion. True when a menu grab took it.
pub fn motion(ctx: *Context, x: i32, y: i32) bool {
    defer checkKeyNav(ctx);
    if (ctx.tracker) |*t| {
        trackMotion(ctx, t, x, y);
        return true;
    }
    if (ctx.title_grab) |*g| {
        if (g.started) {
            g.x += x - g.dx;
            g.y += y - g.dy;
            g.dx = x;
            g.dy = y;
            g.menu.move(g.x, g.y, 1);
        } else if (@abs(x - g.dx) > move_threshold or @abs(y - g.dy) > move_threshold) {
            g.started = true;
        }
        return true;
    }
    if (ctx.close_grab) |g| {
        const m = g.menu;
        const over = hk(ctx).menu_at(hk(ctx).ctx, x, y) == m and m.partAt(x - m.frame_x, y - m.frame_y) == .close_button;
        if (over != m.close_pushed) {
            m.close_pushed = over;
            m.changed();
        }
        return true;
    }
    if (ctx.scroll != null) {
        scrollMotion(ctx, x, y);
        return false;
    }
    // handleMotionNotify's ScrollableMenus.
    if (ctx.prefs.scrollable_menus) {
        const r = hk(ctx).head_for_point(hk(ctx).ctx, x, y);
        if (ctx.jump_back_pending or x <= r.x + 1 or x >= r.x + r.w - 2 or y <= r.y + 1 or y >= r.y + r.h - 2) {
            if (hk(ctx).menu_at(hk(ctx).ctx, x, y)) |m| startScroll(ctx, m);
        }
    }
    return false;
}

/// A button release. True when a menu grab took it.
pub fn release(ctx: *Context, button: u32) bool {
    defer checkKeyNav(ctx);
    if (ctx.tracker) |t| {
        if (button == t.button) {
            ctx.tracker = null;
            trackRelease(ctx, t);
            scrollPressEnd(ctx);
        }
        return true;
    }
    if (ctx.title_grab) |g| {
        if (button == g.button) {
            ctx.title_grab = null;
            scrollPressEnd(ctx);
        }
        return true;
    }
    if (ctx.close_grab) |g| {
        if (button == g.button) {
            ctx.close_grab = null;
            const m = g.menu;
            const execute = m.close_pushed;
            m.close_pushed = false;
            m.changed();
            if (execute) m.closeClick();
            scrollPressEnd(ctx);
        }
        return true;
    }
    return false;
}

/// A timer the compositor armed for menus fired.
pub fn timerFired(ctx: *Context, t: Timer) void {
    defer checkKeyNav(ctx);
    switch (t) {
        .select_delay => if (ctx.tracker) |*tr| {
            // delaySelection.
            if (!tr.delay_armed) return;
            tr.delay_armed = false;
            if (Menu.find(ctx)) |f| {
                if (tr.delay_menu == f.menu or tr.delay_flag) f.menu.selectEntry(f.menu.entryAt(f.y));
            }
            if (tr.delay_flag) tr.delayed_select = false;
        },
        .scroll => if (ctx.scroll_timer) |st| {
            ctx.scroll_timer = null;
            if (st.drag) st.menu.dragScroll() else st.menu.scrollCallback();
        },
        .jump_back => if (ctx.jump_back) |j| {
            // callback_leaving.
            ctx.jump_back = null;
            ctx.jump_back_pending = false;
            j.menu.has_jump_back = false;
            j.menu.move(j.ox, j.oy, 1);
        },
    }
}

/// wMenuScroll's start.
fn startScroll(ctx: *Context, m: *Menu) void {
    const omenu = m.parentMenu();
    // The pending jump back keeps its place but its timer stops.
    if (omenu.has_jump_back) hk(ctx).cancel_timer(hk(ctx).ctx, .jump_back);
    const jump_back = !ctx.prefs.wrap_menus or omenu.app_menu;
    if (!ctx.prefs.wrap_menus) omenu.raiseMenus(1) else m.raiseMenus(0);
    ctx.scroll = .{ .menu = m, .omenu = omenu, .jump_back = jump_back, .old_x = omenu.frame_x, .old_y = omenu.frame_y };
    if (!m.timer) m.scrollCallback();
}

fn scrollMotion(ctx: *Context, x: i32, y: i32) void {
    const s = &ctx.scroll.?;
    const near = s.menu.pointNearBorder(x, y);
    const smenu = hk(ctx).menu_at(hk(ctx).ctx, x, y);
    if ((smenu == null and !near) or (smenu != null and smenu.?.parentMenu() != s.omenu)) return endScroll(ctx);
    const r = hk(ctx).head_for_point(hk(ctx).ctx, x, y);
    const on_x = x <= r.x + 1 or x >= r.x + r.w - 2;
    const on_y = y <= r.y + 1 or y >= r.y + r.h - 2;
    if (!(on_x or on_y) and !s.jump_back) return endScroll(ctx);
    if (s.menu.timer and (smenu != s.menu or (!on_y and !on_x))) s.menu.stopTimer();
    if (smenu) |sm| s.menu = sm;
    if (!s.menu.timer) s.menu.scrollCallback();
}

/// wMenuScroll's end: the jump back is armed.
fn endScroll(ctx: *Context) void {
    const s = ctx.scroll orelse return;
    ctx.scroll = null;
    s.menu.stopTimer();
    if (s.jump_back) {
        if (!s.omenu.has_jump_back) {
            if (ctx.jump_back) |old| old.menu.has_jump_back = false;
            ctx.jump_back = .{ .menu = s.omenu, .ox = s.old_x, .oy = s.old_y };
            s.omenu.has_jump_back = true;
            ctx.jump_back_pending = true;
        }
        hk(ctx).arm_timer(hk(ctx).ctx, .jump_back, jump_back_delay);
    }
}

/// Call before handling any button press: wMenuScroll looks at presses.
pub fn scrollPressStart(ctx: *Context, x: i32, y: i32) void {
    if (ctx.scroll == null) return;
    const sc = &ctx.scroll.?;
    const o = sc.omenu;
    sc.press_on_title = x >= o.frame_x and x <= o.frame_x + o.outerWidth() and y >= o.frame_y and y <= o.frame_y + o.top_width;
}

/// Call after handling a press, and after a release: once the press's own
/// grab is over, wMenuScroll decides whether to go on.
pub fn scrollPressEnd(ctx: *Context) void {
    if (ctx.grabbing()) return;
    if (ctx.scroll == null) return;
    const s = &ctx.scroll.?;
    const on_title = s.press_on_title orelse return;
    s.press_on_title = null;
    const p = hk(ctx).pointer(hk(ctx).ctx);
    const smenu = hk(ctx).menu_at(hk(ctx).ctx, p.x, p.y);
    if (smenu == null or (smenu.?.buttoned and smenu != s.omenu)) {
        endScroll(ctx);
    } else if (smenu == s.omenu and on_title) {
        s.jump_back = false;
        endScroll(ctx);
    }
}

/// A key press. True when menus took it (keyboard navigation grabs the
/// keyboard). `sym` is the unshifted keysym, `ch` the first byte the key
/// types (0 for none).
pub fn key(ctx: *Context, sym_: u32, ch: u8) bool {
    if (ctx.scroll != null) endScroll(ctx);
    if (ctx.keynav == null) return false;
    const nav = &ctx.keynav.?;
    const lvl = nav.levels[nav.depth - 1];
    const m = lvl.menu;
    var sym = sym_;
    if (ctx.prefs.vi_key_menus) sym = switch (sym) {
        'h' => keysym.Left,
        'j' => keysym.Down,
        'k' => keysym.Up,
        'l' => keysym.Right,
        else => sym,
    };
    var done: u2 = 0;
    switch (sym) {
        keysym.Escape => done = 1,
        keysym.Home, keysym.KP_Home => {
            m.selectEntry(0);
            m.makeVisible();
        },
        keysym.End, keysym.KP_End => {
            m.selectEntry(m.count() - 1);
            m.makeVisible();
        },
        keysym.Up, keysym.KP_Up => {
            if (m.selected <= 0) m.selectEntry(m.count() - 1) else m.selectEntry(m.selected - 1);
            m.makeVisible();
        },
        keysym.Down, keysym.KP_Down => {
            if (m.selected < 0) {
                m.selectEntry(0);
            } else if (m.selected == m.count() - 1) {
                m.selectEntry(0);
            } else if (m.selected < m.count() - 1) m.selectEntry(m.selected + 1);
            m.makeVisible();
        },
        keysym.Right, keysym.KP_Right => if (m.selected >= 0) {
            const e = m.entry(m.selected);
            if (e.cascade >= 0 and m.cascades.items.len > 0) if (m.cascadeOf(e)) |c| {
                if (c.count() > 0) {
                    c.selectEntry(0);
                    KeyNav.start(c);
                }
            };
        },
        keysym.Left, keysym.KP_Left => if (m.parent) |par| {
            if (par.selected >= 0) {
                m.selectEntry(-1);
                m.moveMenus(lvl.old_x, lvl.old_y);
                nav.depth -= 1;
                if (nav.depth == 0) ctx.keynav = null;
            }
        },
        keysym.Return, keysym.KP_Enter => done = 2,
        else => if (ch != 0) {
            const idx = m.checkKey(ch);
            if (idx >= 0) m.selectEntry(idx);
        },
    }
    if (done != 0) keyNavFinish(ctx, done) else checkKeyNav(ctx);
    return true;
}

/// keyboardMenu's loop ends when its menu is unmapped.
/// Ends keyboard navigation without running anything, as a button press
/// does in keyboardMenu.
pub fn endKeyNav(ctx: *Context) void {
    keyNavFinish(ctx, 1);
}

fn checkKeyNav(ctx: *Context) void {
    if (ctx.keynav == null) return;
    const n = &ctx.keynav.?;
    if (!n.levels[n.depth - 1].menu.mapped) keyNavFinish(ctx, 1);
}

/// The end of keyboardMenu at every level, innermost first: the
/// innermost runs the selected entry when `done` is 2.
fn keyNavFinish(ctx: *Context, done_: u2) void {
    const nav = ctx.keynav orelse return;
    ctx.keynav = null;
    var done = done_;
    var i = nav.depth;
    while (i > 0) {
        i -= 1;
        const lvl = nav.levels[i];
        const m = lvl.menu;
        const e: ?*Entry = if (done == 2 and m.selected >= 0) m.entry(m.selected) else null;
        done = 1;
        if (e) |en| if (en.callback != null and en.enabled and en.cascade < 0) {
            m.selectEntry(-1);
            if (!m.buttoned) {
                m.unmap();
                m.moveMenus(lvl.old_x, lvl.old_y);
            }
            m.closeCascade();
            en.callback.?(m, en);
            continue;
        };
        if (!m.buttoned) {
            m.unmap();
            m.moveMenus(lvl.old_x, lvl.old_y);
        }
        m.selectEntry(-1);
    }
}

/// Drops the loop state that refers to a menu that is going away.
fn forgetMenu(ctx: *Context, m: *Menu) void {
    if (ctx.tracker) |t| if (t.desc == m or t.menu == m or t.smenu == m or t.delay_menu == m or t.then_deselect == m) {
        var tt = t;
        cancelDelay(ctx, &tt);
        ctx.tracker = null;
    };
    if (ctx.title_grab) |g| if (g.menu == m) {
        ctx.title_grab = null;
    };
    if (ctx.close_grab) |g| if (g.menu == m) {
        ctx.close_grab = null;
    };
    if (ctx.scroll) |s| if (s.menu == m or s.omenu == m) {
        ctx.scroll = null;
    };
    if (ctx.keynav) |*n| {
        for (n.levels[0..n.depth]) |l| if (l.menu == m) {
            ctx.keynav = null;
            break;
        };
    }
}

// ---- tests ----

const testing = std.testing;

pub const TestEnv = struct {
    lib: font.Library,
    theme: @import("theme.zig").Theme,
    ctx: Context,
    pointer: Point = .{ .x = 0, .y = 0 },
    menus: [8]?*Menu = @splat(null),

    fn hooks(env: *TestEnv) Hooks {
        const H = struct {
            fn self(c: *anyopaque) *TestEnv {
                return @ptrCast(@alignCast(c));
            }
            fn head(_: *anyopaque) Rect {
                return .{ .x = 0, .y = 0, .w = 1024, .h = 768 };
            }
            fn headAt(_: *anyopaque, _: i32, _: i32) Rect {
                return head(undefined);
            }
            fn pointer(c: *anyopaque) Point {
                return self(c).pointer;
            }
            fn width(_: *anyopaque) i32 {
                return 1024;
            }
            fn menuAt(c: *anyopaque, x: i32, y: i32) ?*Menu {
                for (self(c).menus) |slot| {
                    const m = slot orelse continue;
                    for ([_]*Menu{ m, m.brother }) |mm| {
                        if (mm.mapped and x >= mm.frame_x and y >= mm.frame_y and x < mm.frame_x + mm.outerWidth() and y < mm.frame_y + mm.outerHeight()) return mm;
                    }
                }
                return null;
            }
            fn menuNoop(_: *anyopaque, _: *Menu) void {}
            fn level(_: *anyopaque, _: *Menu, _: bool) void {}
            fn arm(_: *anyopaque, _: Timer, _: u32) void {}
            fn cancel(_: *anyopaque, _: Timer) void {}
        };
        return .{
            .ctx = env,
            .head_for_pointer = H.head,
            .head_for_point = H.headAt,
            .pointer = H.pointer,
            .screen_width = H.width,
            .menu_at = H.menuAt,
            .raise = H.menuNoop,
            .lower = H.menuNoop,
            .set_level = H.level,
            .arm_timer = H.arm,
            .cancel_timer = H.cancel,
            .destroyed = H.menuNoop,
        };
    }

    pub fn init(env: *TestEnv) !void {
        const gpa = testing.allocator;
        env.menus = @splat(null);
        env.pointer = .{ .x = 0, .y = 0 };
        env.lib = try font.Library.init(gpa, .{ .system_config_only = true });
        env.theme = try @import("theme.zig").Theme.initDefaults(gpa);
        const t = &env.theme;
        env.ctx = .{
            .gpa = gpa,
            .hooks = env.hooks(),
            .style = .{
                .title_font = try env.lib.getFont(t.menu_title_font),
                .entry_font = try env.lib.getFont(t.menu_text_font),
                .title_texture = &t.menu_title_texture,
                .item_texture = &t.menu_text_texture,
                .aux_texture = texture.Texture.makeSolid(.{ .red = 0xaaaa, .green = 0xaaaa, .blue = 0xaaaa }),
                .title_color = t.menu_title_color,
                .text_color = t.menu_text_color,
                .disabled_color = t.menu_disabled_color,
                .highlight_color = t.highlight_color,
                .highlight_text_color = t.highlight_text_color,
                .border_color = t.frame_border_color,
                .close_button = &t.button_close,
            },
        };
    }

    pub fn deinit(env: *TestEnv) void {
        // The first menu owns the others as cascades.
        if (env.menus[0]) |m| m.destroy(true);
        env.theme.deinit();
        env.lib.deinit();
    }
};

var test_runs: u32 = 0;
fn countRun(_: *Menu, _: *Entry) void {
    test_runs += 1;
}

test "menu layout, cascades and pointer tracking" {
    try font.skipWithoutGoldenFonts();
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const ctx = &env.ctx;
    const root = try Menu.create(ctx, "Applications", true);
    env.menus[0] = root;
    const sub = try Menu.create(ctx, "Sub", false);
    _ = try root.addCallback("Run", countRun, 0);
    const c = try root.addCallback("Cascade", null, 0);
    try root.setCascade(c, sub);
    env.menus[1] = sub;
    _ = try sub.addCallback("Inner", countRun, 0);
    try root.realize();
    // Liberation Sans 12 px: 14 px high, so 20 px entries and a 22 px
    // title; two entries are 39 px, plus the title and the border.
    try testing.expectEqual(@as(i32, 20), root.entry_height);
    try testing.expectEqual(@as(i32, 22), root.top_width);
    try testing.expectEqual(@as(i32, 22 + 39 + 2), root.outerHeight());
    // The title (and its button space) sets the width here.
    const tw = try ctx.style.title_font.widthOfString("Applications");
    try testing.expectEqual(tw + 22 + 16, root.width);

    root.mapAt(100, 100, false);
    // Press on "Cascade" (entry 1): the cascade opens to the right,
    // aligned with the entry.
    env.pointer = .{ .x = 110, .y = 101 + 22 + 25 };
    press(ctx, root, .{ .button = 3, .x = env.pointer.x, .y = env.pointer.y });
    try testing.expect(sub.mapped);
    try testing.expectEqual(root.frame_x + root.outerWidth(), sub.frame_x);
    try testing.expectEqual(@as(i32, 100 + 20 + 22 - 22), sub.frame_y);
    // Drag onto the inner entry and release: it runs and all menus close.
    env.pointer = .{ .x = sub.frame_x + 10, .y = sub.frame_y + 1 + 22 + 5 };
    try testing.expect(motion(ctx, env.pointer.x, env.pointer.y));
    try testing.expectEqual(@as(i32, 0), sub.selected);
    test_runs = 0;
    try testing.expect(release(ctx, 3));
    try testing.expectEqual(@as(u32, 1), test_runs);
    try testing.expect(!sub.mapped and !root.mapped);

    // Rendering paints the frame border black.
    root.mapAt(0, 0, false);
    const w: u32 = @intCast(root.outerWidth());
    const h: u32 = @intCast(root.outerHeight());
    const px = try testing.allocator.alloc(u8, w * h * 4);
    defer testing.allocator.free(px);
    render(root, .{ .width = w, .height = h, .pixels = px });
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, px[0..3]);
}

test "keyboard navigation runs the entry and tears down" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const ctx = &env.ctx;
    const root = try Menu.create(ctx, "Menu", true);
    env.menus[0] = root;
    const sub = try Menu.create(ctx, "Sub", false);
    _ = try root.addCallback("Alpha", countRun, 0);
    try root.setCascade(try root.addCallback("Beta", null, 0), sub);
    _ = try sub.addCallback("Gamma", countRun, 0);
    root.mapAt(10, 10, true);
    try testing.expect(ctx.keynav != null);
    _ = key(ctx, 'b', 'b');
    try testing.expectEqual(@as(i32, 1), root.selected);
    _ = key(ctx, keysym.Right, 0);
    try testing.expectEqual(@as(i32, 0), sub.selected);
    _ = key(ctx, keysym.Left, 0);
    try testing.expectEqual(@as(i32, -1), sub.selected);
    _ = key(ctx, keysym.Right, 0);
    test_runs = 0;
    _ = key(ctx, keysym.Return, 0);
    try testing.expectEqual(@as(u32, 1), test_runs);
    try testing.expect(ctx.keynav == null and !root.mapped and !sub.mapped);
}
