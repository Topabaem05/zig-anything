//! Zig port of stacks.ts: the Stack class and half().
const std = @import("std");
const zart = @import("zart.zig");

pub const Stack = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList([]const u8) = .empty,
    capacity: f64,

    pub fn init(gpa: std.mem.Allocator, capacity: f64) !Stack {
        // `!(capacity >= 1)`: NaN fails too.
        if (!(capacity >= 1)) {
            zart.message("capacity must be at least 1", .{});
            return error.RangeError;
        }
        return .{ .gpa = gpa, .capacity = capacity };
    }

    pub fn push(self: *Stack, item: []const u8) !f64 {
        if (@as(f64, @floatFromInt(self.items.items.len)) >= self.capacity) {
            zart.message("stack is full", .{});
            return error.RangeError;
        }
        try self.items.append(self.gpa, try self.gpa.dupe(u8, item));
        return @floatFromInt(self.items.items.len);
    }

    pub fn pop(self: *Stack) !?[]const u8 {
        return self.items.pop();
    }

    pub fn peek(self: *Stack) !?[]const u8 {
        const n = self.items.items.len;
        return if (n == 0) null else self.items.items[n - 1];
    }

    pub fn size(self: *Stack) !f64 {
        return @floatFromInt(self.items.items.len);
    }
};

pub fn half(x: f64) !f64 {
    return x / 2;
}
