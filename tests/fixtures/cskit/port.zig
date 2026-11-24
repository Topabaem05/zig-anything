//! Zig port of TextKit.cs (Acme.Text.TextKit).
const std = @import("std");
const zart = @import("zart.zig");

pub fn Clamp(x: i64, lo: i64, hi: i64) !i64 {
    if (lo > hi) {
        zart.message("lo > hi", .{});
        return error.ArgumentException;
    }
    return @max(lo, @min(x, hi));
}

pub fn Mean(xs: []const f64) !f64 {
    if (xs.len == 0) {
        zart.message("empty", .{});
        return error.DivideByZeroException;
    }
    var t: f64 = 0;
    for (xs) |x| t += x;
    return t / @as(f64, @floatFromInt(xs.len));
}

pub fn CountVowels(s: []const u8) !i32 {
    var n: i32 = 0;
    for (s) |c| if (std.mem.indexOfScalar(u8, "aeiouAEIOU", c) != null) {
        n += 1;
    };
    return n;
}

pub fn Range(gpa: std.mem.Allocator, n: i32) ![]const i32 {
    if (n < 0 or n > 1000) {
        zart.message("out of range", .{});
        return error.ArgumentOutOfRangeException;
    }
    const out = try gpa.alloc(i32, @intCast(n));
    for (out, 0..) |*x, i| x.* = @as(i32, @intCast(i)) *% @as(i32, @intCast(i));
    return out;
}

pub fn Noop(x: i32) !void {
    _ = x;
}
