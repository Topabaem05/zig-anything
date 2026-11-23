//! Values of the zig-anything codec on the core side: parse, compare, render.
//! The codec itself is defined in runtime/zart.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const zart = @import("runtime/zart.zig");
pub const Value = std.json.Value;

pub const Options = struct {
    /// Relative tolerance for floats (absolute when both are below 1).
    float_tolerance: f64 = 0,
    ignore_key_order: bool = false,
};

pub fn parse(arena: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{});
}

/// Compact JSON with the codec rules.
pub fn render(arena: Allocator, v: Value) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    zart.writeValue(&aw.writer, v) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn asInt(v: Value) ?i128 {
    return switch (v) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i128, s, 10) catch null,
        .object => if (zart.marker(v, "$int")) |s|
            (if (s == .string) std.fmt.parseInt(i128, s.string, 10) catch null else null)
        else
            null,
        else => null,
    };
}

fn asFloat(v: Value) ?f64 {
    return switch (v) {
        .float => |f| f,
        .object => blk: {
            if (zart.marker(v, "$nan") != null) break :blk std.math.nan(f64);
            if (zart.marker(v, "$negzero") != null) break :blk -@as(f64, 0.0);
            if (zart.marker(v, "$inf")) |s| break :blk if (s == .integer and s.integer < 0) -std.math.inf(f64) else std.math.inf(f64);
            break :blk null;
        },
        else => null,
    };
}

pub fn floatEqual(a: f64, b: f64, tol: f64) bool {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.isNan(a) and std.math.isNan(b);
    if (a == b) return std.math.signbit(a) == std.math.signbit(b);
    if (tol <= 0 or std.math.isInf(a) or std.math.isInf(b)) return false;
    const scale = @max(1.0, @max(@abs(a), @abs(b)));
    return @abs(a - b) <= tol * scale;
}

/// Integers and floats are different (Python prints 1 and 1.0 differently).
/// Key order matters unless `ignore_key_order`.
pub fn equal(a: Value, b: Value, o: Options) bool {
    if (asInt(a)) |x| return if (asInt(b)) |y| x == y else false;
    if (asFloat(a)) |x| return if (asFloat(b)) |y| floatEqual(x, y, o.float_tolerance) else false;
    if (asInt(b) != null or asFloat(b) != null) return false;
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and b.bool == x,
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (b != .array or b.array.items.len != x.items.len) break :blk false;
            for (x.items, b.array.items) |p, q| if (!equal(p, q, o)) break :blk false;
            break :blk true;
        },
        .object => |x| blk: {
            if (b != .object or b.object.count() != x.count()) break :blk false;
            if (o.ignore_key_order) {
                var it = x.iterator();
                while (it.next()) |e| {
                    const other = b.object.get(e.key_ptr.*) orelse break :blk false;
                    if (!equal(e.value_ptr.*, other, o)) break :blk false;
                }
                break :blk true;
            }
            const ka = x.keys();
            const kb = b.object.keys();
            for (ka, kb, x.values(), b.object.values()) |k1, k2, v1, v2| {
                if (!std.mem.eql(u8, k1, k2) or !equal(v1, v2, o)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

/// Result of one call: `{"ok": v}` or `{"err": {"type", "message"}}`.
pub const Outcome = union(enum) {
    ok: Value,
    err: struct { type: []const u8, message: []const u8 },
    /// The program crashed (C units): "crash:SEGV" etc.
    crash: []const u8,
};

pub fn outcome(v: Value) !Outcome {
    if (v != .object) return error.InvalidOutcome;
    if (v.object.get("ok")) |ok| return .{ .ok = ok };
    if (v.object.get("crash")) |c| return .{ .crash = if (c == .string) c.string else "crash" };
    const e = v.object.get("err") orelse return error.InvalidOutcome;
    if (e != .object) return error.InvalidOutcome;
    const t = e.object.get("type") orelse return error.InvalidOutcome;
    const m = e.object.get("message");
    return .{ .err = .{
        .type = if (t == .string) t.string else "Error",
        .message = if (m != null and m.? == .string) m.?.string else "",
    } };
}

pub const CompareOptions = struct {
    values: Options = .{},
    /// Compare error messages as well as error types.
    messages: bool = false,
};

/// Both sides raising the same error type counts as agreement.
pub fn outcomesEqual(a: Outcome, b: Outcome, o: CompareOptions) bool {
    return switch (a) {
        .ok => |x| b == .ok and equal(x, b.ok, o.values),
        .err => |x| b == .err and std.mem.eql(u8, x.type, b.err.type) and
            (!o.messages or std.mem.eql(u8, x.message, b.err.message)),
        .crash => |x| b == .crash and std.mem.eql(u8, x, b.crash),
    };
}

pub fn renderOutcome(arena: Allocator, o: Outcome) ![]const u8 {
    return switch (o) {
        .ok => |v| render(arena, v),
        .err => |e| if (e.message.len > 0)
            std.fmt.allocPrint(arena, "raises {s}: {s}", .{ e.type, e.message })
        else
            std.fmt.allocPrint(arena, "raises {s}", .{e.type}),
        .crash => |c| c,
    };
}

const testing = std.testing;

fn eqText(a: []const u8, b: []const u8, o: Options) !bool {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    return equal(try parse(arena.allocator(), a), try parse(arena.allocator(), b), o);
}

test "numbers: int and float differ, markers compare" {
    try testing.expect(try eqText("1", "1", .{}));
    try testing.expect(!try eqText("1", "1.0", .{}));
    try testing.expect(try eqText("{\"$int\":\"5\"}", "5", .{}));
    try testing.expect(try eqText("{\"$nan\":1}", "{\"$nan\":1}", .{}));
    try testing.expect(!try eqText("{\"$negzero\":1}", "0.0", .{}));
    try testing.expect(!try eqText("0.1", "0.10000000000000002", .{}));
    try testing.expect(try eqText("0.1", "0.10000000000000002", .{ .float_tolerance = 1e-9 }));
    try testing.expect(try eqText("1000000.0", "1000000.0001", .{ .float_tolerance = 1e-9 }));
    try testing.expect(!try eqText("{\"$inf\":1}", "{\"$inf\":-1}", .{ .float_tolerance = 1 }));
}

test "containers and key order" {
    try testing.expect(try eqText("[1,[2,\"x\"]]", "[1,[2,\"x\"]]", .{}));
    try testing.expect(!try eqText("[1,2]", "[1,2,3]", .{}));
    try testing.expect(!try eqText("{\"a\":1,\"b\":2}", "{\"b\":2,\"a\":1}", .{}));
    try testing.expect(try eqText("{\"a\":1,\"b\":2}", "{\"b\":2,\"a\":1}", .{ .ignore_key_order = true }));
    try testing.expect(!try eqText("{\"$tuple\":[1]}", "[1]", .{}));
}

test "outcomes: same error type agrees, messages optional" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try outcome(try parse(a, "{\"err\":{\"type\":\"ValueError\",\"message\":\"bad\"}}"));
    const y = try outcome(try parse(a, "{\"err\":{\"type\":\"ValueError\",\"message\":\"other\"}}"));
    const z = try outcome(try parse(a, "{\"ok\":1}"));
    try testing.expect(outcomesEqual(x, y, .{}));
    try testing.expect(!outcomesEqual(x, y, .{ .messages = true }));
    try testing.expect(!outcomesEqual(x, z, .{}));
    try testing.expectEqualStrings("raises ValueError: bad", try renderOutcome(a, x));
}
