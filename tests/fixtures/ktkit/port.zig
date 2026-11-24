//! Zig port of tests/fixtures/ktkit/TextKit.kt (unit "textkit_kt").
//! Exceptions are returned as errors named after the Java class.

const std = @import("std");
const zart = @import("zart.zig");

pub fn floorMod(a: i32, b: i32) !i32 {
    if (b == 0) {
        zart.message("/ by zero", .{});
        return error.ArithmeticException;
    }
    return @mod(a, b);
}

pub fn checkedAdd(a: i64, b: i64) !i64 {
    return std.math.add(i64, a, b) catch {
        zart.message("long overflow", .{});
        return error.ArithmeticException;
    };
}

pub fn clamp(x: f64, lo: f64, hi: f64) !f64 {
    if (!(lo <= hi)) {
        zart.message("lo > hi", .{});
        return error.IllegalArgumentException;
    }
    return if (x < lo) lo else if (x > hi) hi else x;
}

pub fn cumsum(gpa: std.mem.Allocator, xs: []const i32) ![]const i32 {
    const out = try gpa.alloc(i32, xs.len);
    var s: i32 = 0;
    for (xs, 0..) |x, i| {
        s +%= x;
        out[i] = s;
    }
    return out;
}

/// Java's \s: space, \t, \n, \x0B, \f, \r.
fn isSpace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', 0x0b, 0x0c, '\r' => true,
        else => false,
    };
}

pub fn countWords(s: []const u8) i32 {
    var n: i32 = 0;
    var in_word = false;
    for (s) |c| {
        if (isSpace(c)) {
            in_word = false;
        } else if (!in_word) {
            n += 1;
            in_word = true;
        }
    }
    return n;
}

pub fn repeatWord(gpa: std.mem.Allocator, s: []const u8, n: i32) ![]const u8 {
    if (n < 0 or n > 1000) {
        zart.message("count out of range: {d}", .{n});
        return error.IllegalArgumentException;
    }
    const k: usize = @intCast(n);
    const out = try gpa.alloc(u8, s.len * k);
    for (0..k) |i| @memcpy(out[i * s.len ..][0..s.len], s);
    return out;
}
