//! Helpers for the parts of libwayland that translate-c cannot express:
//! wl_container_of (listeners embedded in a parent struct) and
//! wl_list_for_each.

const c = @import("c");

/// Connects the wl_listener stored in `parent.<field>` to `signal`. When the
/// signal fires, `handler(parent, data)` runs.
pub fn connect(
    signal: *c.struct_wl_signal,
    comptime Parent: type,
    comptime field: []const u8,
    parent: *Parent,
    comptime handler: fn (*Parent, ?*anyopaque) void,
) void {
    const Wrapper = struct {
        fn notify(l: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
            const listener: *c.struct_wl_listener = @ptrCast(l);
            const p: *Parent = @alignCast(@fieldParentPtr(field, listener));
            handler(p, data);
        }
    };
    const l = &@field(parent, field);
    l.* = .{};
    l.notify = Wrapper.notify;
    c.wl_signal_add(signal, l);
}

/// Removes a listener from its signal if it is connected. Safe to call twice.
pub fn disconnect(l: *c.struct_wl_listener) void {
    if (l.link.next != null) c.wl_list_remove(&l.link);
    l.* = .{};
}

/// Iterates a wl_list whose elements embed their link in `T.<field>`.
/// The next element is read before the current one is returned, so the
/// current element may be removed during iteration.
pub fn ListIter(comptime T: type, comptime field: []const u8) type {
    return struct {
        head: *c.struct_wl_list,
        pos: *c.struct_wl_list,

        pub fn init(head: *c.struct_wl_list) @This() {
            return .{ .head = head, .pos = head.next };
        }

        pub fn next(it: *@This()) ?*T {
            if (it.pos == it.head) return null;
            const cur = it.pos;
            it.pos = cur.next;
            return @alignCast(@fieldParentPtr(field, cur));
        }
    };
}
