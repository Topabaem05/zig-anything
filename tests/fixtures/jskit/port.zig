//! Zig port of tests/fixtures/jskit/jskit.ts (unit "jskit"), built to wasm32.
//! JS numbers are f64; errors use JS error class names (error.RangeError).

const std = @import("std");
const zart = @import("zart.zig");

/// Math.max: NaN wins, and +0 is greater than -0.
fn jsMax(a: f64, b: f64) f64 {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f64);
    if (a == 0 and b == 0) return if (std.math.signbit(a) and std.math.signbit(b)) -0.0 else 0.0;
    return if (a > b) a else b;
}

/// Math.min: NaN wins, and -0 is less than +0.
fn jsMin(a: f64, b: f64) f64 {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f64);
    if (a == 0 and b == 0) return if (std.math.signbit(a) or std.math.signbit(b)) -0.0 else 0.0;
    return if (a < b) a else b;
}

pub fn clamp(x: f64, lo: f64, hi: f64) !f64 {
    if (lo > hi) {
        zart.message("lo > hi", .{});
        return error.RangeError;
    }
    return jsMin(jsMax(x, lo), hi);
}

pub fn safeDiv(a: f64, b: f64) !f64 {
    if (b == 0) {
        zart.message("division by zero", .{});
        return error.RangeError;
    }
    return @trunc(a / b);
}

/// UTF-16 code units: code points above U+FFFF count twice.
pub fn utf16Length(s: []const u8) f64 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        n += if (len == 4) 2 else 1;
        i += len;
    }
    return @floatFromInt(n);
}

/// Code points matched by the JS regex class \s.
fn isJsSpace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0d, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

pub fn words(gpa: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: ?usize = null;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(s.len, i + n);
        const cp = std.unicode.utf8Decode(s[i..end]) catch 0xfffd;
        if (isJsSpace(cp)) {
            if (start) |st| try out.append(gpa, s[st..i]);
            start = null;
        } else if (start == null) start = i;
        i = end;
    }
    if (start) |st| try out.append(gpa, s[st..]);
    return out.items;
}

/// `xs.reduce((a, b) => a + b, 0)`: plain left-to-right addition.
pub fn sum(xs: []const f64) f64 {
    var t: f64 = 0;
    for (xs) |x| t += x;
    return t;
}
