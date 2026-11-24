//! Zig port of tests/fixtures/kwkit/kwkit.py: keyword-only and default parameters arrive in order.
const std = @import("std");
const zart = @import("zart.zig");

pub fn poly(x: f64, a: f64, b: f64) !f64 {
    return a * x + b;
}

pub fn clamp(x: i64, lo: i64, hi: i64) !i64 {
    if (lo > hi) {
        zart.message("lo > hi", .{});
        return error.ValueError;
    }
    return @max(lo, @min(x, hi));
}
