//! Zig port of tests/fixtures/phpkit/phpkit.php (unit "phpkit").

const std = @import("std");
const zart = @import("zart.zig");

/// preg_split on runs of non-alphanumeric ASCII, joined by '-', lower-cased.
pub fn slug(gpa: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_word = false;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            if (!in_word and out.items.len > 0) try out.append(gpa, '-');
            try out.append(gpa, std.ascii.toLower(c));
            in_word = true;
        } else {
            in_word = false;
        }
    }
    return out.items;
}

pub fn clamp(x: i64, lo: i64, hi: i64) !i64 {
    if (lo > hi) {
        zart.message("lo > hi", .{});
        return error.InvalidArgumentException;
    }
    return @max(lo, @min(x, hi));
}

/// PHP intdiv: truncates; division by zero and PHP_INT_MIN / -1 throw.
pub fn int_div(a: i64, b: i64) !i64 {
    if (b == 0) {
        zart.message("Division by zero", .{});
        return error.DivisionByZeroError;
    }
    if (a == std.math.minInt(i64) and b == -1) {
        zart.message("Division of PHP_INT_MIN by -1 is not an integer", .{});
        return error.ArithmeticError;
    }
    return @divTrunc(a, b);
}

/// array_sum adds left to right in doubles.
pub fn mean(xs: []const f64) !f64 {
    if (xs.len == 0) {
        zart.message("mean of an empty list", .{});
        return error.ValueError;
    }
    var t: f64 = 0;
    for (xs) |x| t += x;
    return t / @as(f64, @floatFromInt(xs.len));
}

fn isTrimmed(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0 or c == 0x0b;
}

pub fn words(gpa: std.mem.Allocator, s: []const u8, limit: i64) ![]const []const u8 {
    if (limit < 0) {
        zart.message("negative limit", .{});
        return error.ValueError;
    }
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < s.len and out.items.len < @as(usize, @intCast(limit))) {
        while (i < s.len and isTrimmed(s[i])) i += 1;
        if (i >= s.len) break;
        const start = i;
        while (i < s.len and !isTrimmed(s[i])) i += 1;
        try out.append(gpa, s[start..i]);
    }
    return out.items;
}
