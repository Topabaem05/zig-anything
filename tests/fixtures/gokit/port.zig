//! Zig port of tests/fixtures/gokit/gokit.go (unit "gokit").
//! Go errors are compared by message; panics by their message too.

const std = @import("std");
const zart = @import("zart.zig");

pub fn Mean(xs: []const f64) !f64 {
    if (xs.len == 0) {
        zart.message("mean of empty input", .{});
        return error.GoError;
    }
    var s: f64 = 0.0;
    for (xs) |x| s += x;
    return s / @as(f64, @floatFromInt(xs.len));
}

pub fn Clamp(x: i64, lo: i64, hi: i64) !i64 {
    if (lo > hi) {
        zart.message("clamp: lo > hi", .{});
        return error.GoPanic;
    }
    return @max(lo, @min(x, hi));
}

/// Go: truncated division; MinInt64 / -1 wraps to MinInt64 with remainder 0.
pub fn DivMod(a: i64, b: i64) !struct { i64, i64 } {
    if (b == 0) {
        zart.message("runtime error: integer divide by zero", .{});
        return error.GoPanic;
    }
    if (a == std.math.minInt(i64) and b == -1) return .{ a, 0 };
    return .{ @divTrunc(a, b), @rem(a, b) };
}

/// unicode.IsSpace
fn isGoSpace(cp: u21) bool {
    return switch (cp) {
        '\t', '\n', 0x0b, 0x0c, '\r', ' ', 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

pub fn Words(gpa: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: ?usize = null;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(s.len, i + n);
        const cp = std.unicode.utf8Decode(s[i..end]) catch 0xfffd;
        if (isGoSpace(cp)) {
            if (start) |st| try out.append(gpa, s[st..i]);
            start = null;
        } else if (start == null) start = i;
        i = end;
    }
    if (start) |st| try out.append(gpa, s[st..]);
    return out.items;
}

pub fn Reverse(gpa: std.mem.Allocator, s: []const u8) ![]const u8 {
    var cps: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        try cps.append(gpa, s[i..@min(s.len, i + n)]);
        i += n;
    }
    var out: std.ArrayList(u8) = .empty;
    var k = cps.items.len;
    while (k > 0) {
        k -= 1;
        try out.appendSlice(gpa, cps.items[k]);
    }
    return out.items;
}
