//! The compositor's allocator. Modules driven by wlroots callbacks share
//! it instead of each choosing one; library code (config, render, wm)
//! takes an allocator from its caller instead.
//!
//! Unit tests get std.testing.allocator, so a test that leaks or frees
//! twice through these modules fails.

const std = @import("std");
const builtin = @import("builtin");

pub const gpa = if (builtin.is_test) std.testing.allocator else std.heap.c_allocator;
