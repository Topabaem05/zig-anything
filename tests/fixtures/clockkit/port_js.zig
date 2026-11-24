//! Zig port of tests/fixtures/clockkit/clockjs.ts (wasm32).
const std = @import("std");
const zart = @import("zart.zig");

pub fn stamp() f64 {
    return @floatFromInt(zart.timeMs());
}

pub fn roll(sides: f64) !f64 {
    if (sides < 1) {
        zart.message("no sides", .{});
        return error.RangeError;
    }
    return @floor(zart.random() * sides) + 1;
}

pub fn isoDay(gpa: std.mem.Allocator) ![]const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divFloor(zart.timeMs(), 1000)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.allocPrint(gpa, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 });
}
