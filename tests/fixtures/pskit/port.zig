//! Zig port of pskit.ps1.
const std = @import("std");
const zart = @import("zart.zig");

pub fn @"Get-Clamp"(X: i64, Lo: i64, Hi: i64) !i64 {
    if (Lo > Hi) {
        zart.message("lo > hi", .{});
        return error.ArgumentException;
    }
    return @max(Lo, @min(X, Hi));
}

/// `($Words | Where-Object { $_ }) -join $Sep`: empty words drop out.
pub fn @"Join-Words"(gpa: std.mem.Allocator, Words: []const []const u8, Sep: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var first = true;
    for (Words) |w| {
        if (w.len == 0) continue;
        if (!first) try out.appendSlice(gpa, Sep);
        first = false;
        try out.appendSlice(gpa, w);
    }
    return out.items;
}

pub fn @"Get-Vowels"(Text: []const u8) !i32 {
    var n: i32 = 0;
    for (Text) |c| if (std.mem.indexOfScalar(u8, "aeiouAEIOU", c) != null) {
        n += 1;
    };
    return n;
}
