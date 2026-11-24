//! Zig port of tests/fixtures/ktcoll/Coll.kt. Kotlin's nullable types are
//! Zig optionals, List<T> a slice, Map<String, T> a JSON object.
const std = @import("std");
const zart = @import("zart.zig");

pub fn total(xs: []const i32) i64 {
    var t: i64 = 0;
    for (xs) |x| t += x;
    return t;
}

/// String.length counts UTF-16 code units.
fn utf16Len(s: []const u8) i64 {
    var n: i64 = 0;
    const view = std.unicode.Utf8View.initUnchecked(s);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| n += if (cp >= 0x10000) 2 else 1;
    return n;
}

pub fn lengths(gpa: std.mem.Allocator, m: zart.Value) !zart.Value {
    if (m != .object) return error.TypeError;
    var out: std.json.ObjectMap = .empty;
    var it = m.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .string) return error.TypeError;
        try out.put(gpa, e.key_ptr.*, .{ .integer = utf16Len(e.value_ptr.string) });
    }
    return .{ .object = out };
}

pub fn orZero(x: ?i32) i32 {
    return x orelse 0;
}

pub fn greet(gpa: std.mem.Allocator, name: ?[]const u8) ![]const u8 {
    const n = name orelse return "hello, nobody";
    return std.fmt.allocPrint(gpa, "hello, {s}", .{n});
}

pub fn firstOrNull(xs: []const []const u8) ?[]const u8 {
    return if (xs.len > 0) xs[0] else null;
}

pub fn evens(gpa: std.mem.Allocator, xs: []const i32) ![]const i32 {
    if (xs.len > 100) {
        zart.message("too many", .{});
        return error.IllegalArgumentException;
    }
    var out: std.ArrayList(i32) = .empty;
    for (xs) |x| if (@rem(x, 2) == 0) try out.append(gpa, x);
    return out.items;
}
