//! Zig port of asynckit.ts: async functions are computed synchronously;
//! the wrapper returns Promises.
const std = @import("std");
const zart = @import("zart.zig");

pub fn double(x: f64) !f64 {
    return x * 2;
}

pub fn safeDiv(a: f64, b: f64) !f64 {
    if (b == 0) {
        zart.message("division by zero", .{});
        return error.RangeError;
    }
    return a / b;
}

pub fn plain(x: f64) !f64 {
    return x + 1;
}
