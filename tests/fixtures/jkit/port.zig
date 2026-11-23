//! Zig port of tests/fixtures/jkit/TextOps.java (unit "textops").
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

pub fn cumsum(gpa: std.mem.Allocator, xs: []const i32) ![]const i32 {
    const out = try gpa.alloc(i32, xs.len);
    var s: i32 = 0;
    for (xs, 0..) |x, i| {
        s +%= x;
        out[i] = s;
    }
    return out;
}

/// UTF-16 code units of a UTF-8 string.
fn utf16(gpa: std.mem.Allocator, s: []const u8) ![]const u16 {
    var out: std.ArrayList(u16) = .empty;
    // Strings from the codec are valid UTF-8 (the JSON parser checks them).
    const view = std.unicode.Utf8View.initUnchecked(s);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            try out.append(gpa, @intCast(0xd800 + (v >> 10)));
            try out.append(gpa, @intCast(0xdc00 + (v & 0x3ff)));
        } else try out.append(gpa, @intCast(cp));
    }
    return out.items;
}

pub fn isPalindrome(gpa: std.mem.Allocator, s: []const u8) !bool {
    const u = try utf16(gpa, s);
    if (u.len < 2) return true;
    var i: usize = 0;
    var j: usize = u.len - 1;
    while (i < j) : ({
        i += 1;
        j -= 1;
    }) {
        if (u[i] != u[j]) return false;
    }
    return true;
}

fn isJavaRegexSpace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', 0x0b, 0x0c, '\r' => true,
        else => false,
    };
}

pub fn countWords(s: []const u8) i32 {
    // String.trim(): drop leading and trailing chars <= U+0020.
    var a: usize = 0;
    var b: usize = s.len;
    while (a < b and s[a] <= 0x20) a += 1;
    while (b > a and s[b - 1] <= 0x20) b -= 1;
    const t = s[a..b];
    if (t.len == 0) return 0;
    // split("\\s+"): trailing empty strings are removed; a leading empty
    // string stays (t cannot start with \s after trim, except \x0b..\x0c
    // which trim removes too).
    var n: i32 = 1;
    var i: usize = 0;
    while (i < t.len) {
        if (isJavaRegexSpace(t[i])) {
            while (i < t.len and isJavaRegexSpace(t[i])) i += 1;
            if (i < t.len) n += 1;
        } else i += 1;
    }
    return n;
}

pub fn checkedAdd(a: i64, b: i64) !i64 {
    return std.math.add(i64, a, b) catch {
        zart.message("long overflow", .{});
        return error.ArithmeticException;
    };
}
