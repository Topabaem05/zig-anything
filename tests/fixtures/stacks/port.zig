//! Zig port of stacks.py: the Stack class and total().

const std = @import("std");
const zart = @import("zart.zig");

pub const Stack = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList([]const u8) = .empty,
    capacity: i64,

    pub fn init(gpa: std.mem.Allocator, capacity: i64) !Stack {
        if (capacity < 1) {
            zart.message("capacity must be at least 1", .{});
            return error.ValueError;
        }
        return .{ .gpa = gpa, .capacity = capacity };
    }

    pub fn push(self: *Stack, item: []const u8) !i64 {
        if (@as(i64, @intCast(self.items.items.len)) >= self.capacity) {
            zart.message("stack is full", .{});
            return error.OverflowError;
        }
        // Method arguments live only during the call: keep a copy.
        try self.items.append(self.gpa, try self.gpa.dupe(u8, item));
        return @intCast(self.items.items.len);
    }

    pub fn pop(self: *Stack) !?[]const u8 {
        return self.items.pop();
    }

    pub fn peek(self: *Stack) !?[]const u8 {
        const n = self.items.items.len;
        return if (n == 0) null else self.items.items[n - 1];
    }

    pub fn size(self: *Stack) !i64 {
        return @intCast(self.items.items.len);
    }
};

pub fn half(x: f64) !f64 {
    return x / 2;
}
