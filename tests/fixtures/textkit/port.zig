//! Zig port of tests/fixtures/textkit/textkit.py (unit "textkit").

const std = @import("std");
const zart = @import("zart.zig");

/// Lower-case ASCII words joined by '-'. Every other code point separates words.
pub fn slug(gpa: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_word = false;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (n == 1 and std.ascii.isAlphanumeric(s[i])) {
            if (!in_word and out.items.len > 0) try out.append(gpa, '-');
            try out.append(gpa, std.ascii.toLower(s[i]));
            in_word = true;
        } else {
            in_word = false;
        }
        i += n;
    }
    return out.items;
}

/// `sum(xs) / len(xs)`. Python 3.12+ sums floats with Neumaier compensation.
pub fn mean(xs: []const f64) !f64 {
    if (xs.len == 0) {
        zart.message("division by zero", .{});
        return error.ZeroDivisionError;
    }
    var total: f64 = 0.0;
    var c: f64 = 0.0;
    for (xs) |x| {
        const t = total + x;
        if (@abs(total) >= @abs(x)) {
            c += (total - t) + x;
        } else {
            c += (x - t) + total;
        }
        total = t;
    }
    if (c != 0 and std.math.isFinite(c)) total += c;
    return total / @as(f64, @floatFromInt(xs.len));
}

pub fn clamp(x: i64, lo: i64, hi: i64) !i64 {
    if (lo > hi) {
        zart.message("lo > hi", .{});
        return error.ValueError;
    }
    return @max(lo, @min(x, hi));
}

/// Vowel counts in order of first appearance.
pub fn vowels(gpa: std.mem.Allocator, s: []const u8) !zart.Value {
    var obj: std.json.ObjectMap = .empty;
    for (s, 0..) |ch, i| {
        if (std.mem.indexOfScalar(u8, "aeiouAEIOU", ch) == null) continue;
        const key = s[i .. i + 1];
        const gop = try obj.getOrPut(gpa, key);
        if (!gop.found_existing) gop.value_ptr.* = .{ .integer = 0 };
        gop.value_ptr.integer += 1;
    }
    return .{ .object = obj };
}

/// Code points that Python's `str.isspace()` accepts.
fn isPySpace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0d, 0x1c...0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// `s.split()[:limit]`.
pub fn split_words(gpa: std.mem.Allocator, s: []const u8, limit: i64) ![]const []const u8 {
    if (limit < 0) {
        zart.message("negative limit", .{});
        return error.ValueError;
    }
    var words: std.ArrayList([]const u8) = .empty;
    var start: ?usize = null;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(s.len, i + n);
        const cp = std.unicode.utf8Decode(s[i..end]) catch 0xfffd;
        if (isPySpace(cp)) {
            if (start) |st| try words.append(gpa, s[st..i]);
            start = null;
        } else if (start == null) {
            start = i;
        }
        i = end;
    }
    if (start) |st| try words.append(gpa, s[st..]);
    const keep: usize = @intCast(@min(limit, @as(i64, @intCast(words.items.len))));
    return words.items[0..keep];
}

test "mean uses compensated summation like Python" {
    const xs = [_]f64{ 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1 };
    try std.testing.expectEqual(@as(f64, 0.1), try mean(&xs));
}
