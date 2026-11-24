//! Zig port of tests/fixtures/clockkit/clockkit.py. zart.time() and
//! zart.random() give the same values as the pinned original.
const std = @import("std");
const zart = @import("zart.zig");

pub fn ticket(gpa: std.mem.Allocator, prefix: []const u8, digits: i64) ![]const u8 {
    if (digits < 0 or digits > 20) {
        zart.message("digits out of range", .{});
        return error.ValueError;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(gpa, "{s}-{d}-", .{ prefix, @as(i64, @intFromFloat(@trunc(zart.time()))) });
    var i: i64 = 0;
    while (i < digits) : (i += 1) try out.append(gpa, '0' + @as(u8, @intCast(zart.randint(0, 9))));
    return out.items;
}

pub fn jitter(x: f64) f64 {
    return x + zart.random();
}

pub fn year() i64 {
    const secs: u64 = @intFromFloat(@max(0, zart.time()));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    return es.getEpochDay().calculateYearDay().year;
}
