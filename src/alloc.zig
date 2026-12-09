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

/// With -Dleak-check, logs every allocation not freed yet, with where it
/// was made. Returns false when something leaked.
pub fn checkLeaks() bool {
    if (builtin.is_test or !leak_check) return true;
    return safe_allocator.deinit() == 0;
}
