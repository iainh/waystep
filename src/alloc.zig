//! The compositor's allocator. Modules driven by wlroots callbacks share
//! it instead of each choosing one; library code (config, render, wm)
//! takes an allocator from its caller instead.
//!
//! Unit tests get std.testing.allocator, so a test that leaks or frees
//! twice through these modules fails. A build with -Dleak-check uses a
//! SafeAllocator, which `checkLeaks` reports on at exit.

const std = @import("std");
const builtin = @import("builtin");
const leak_check = @import("build_options").leak_check;

var safe_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});

pub const gpa = if (builtin.is_test)
    std.testing.allocator
else if (leak_check)
    safe_allocator.allocator()
else
    std.heap.c_allocator;

/// Gives each allocation of 64 KiB or more, such as a pixel buffer, its
/// own mapping, so freeing it returns the memory to the system. glibc
/// otherwise raises this threshold to the largest block freed so far,
/// and keeps the buffers of closed windows in its heap.
pub fn init() void {
    if (builtin.is_test or leak_check or !builtin.target.abi.isGnu()) return;
    const M_MMAP_THRESHOLD = -3;
    _ = mallopt(M_MMAP_THRESHOLD, 64 * 1024);
}

extern "c" fn mallopt(param: c_int, value: c_int) c_int;

/// With -Dleak-check, logs every allocation not freed yet, with where it
/// was made. Returns false when something leaked.
pub fn checkLeaks() bool {
    if (builtin.is_test or !leak_check) return true;
    return safe_allocator.deinit() == 0;
}
