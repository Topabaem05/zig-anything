//! Trap inputs: deterministic variants of the user's inputs that often show
//! behavior differences between languages (Unicode case rules, number parsing,
//! empty and very long values).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Input = @import("case.zig").Input;

const long_x: []const u8 = blk: {
    var a: [300]u8 = undefined;
    @memset(&a, 'x');
    const final = a;
    break :blk &final;
};

pub const values = [_]struct { tag: []const u8, value: []const u8 }{
    .{ .tag = "empty", .value = "" },
    .{ .tag = "sharp-s", .value = "stra\u{df}e" }, // ß: upper() gives "SS" in Python
    .{ .tag = "dotted-i", .value = "\u{130}stanbul" }, // İ
    .{ .tag = "dotless-i", .value = "\u{131}d" }, // ı
    .{ .tag = "kelvin", .value = "\u{212a}elvin" }, // K (KELVIN SIGN)
    .{ .tag = "emoji", .value = "hi \u{1f600}" },
    .{ .tag = "neg-zero", .value = "-0" },
    .{ .tag = "nan", .value = "NaN" },
    .{ .tag = "huge", .value = "1e309" },
    .{ .tag = "space", .value = " 42 " },
    .{ .tag = "long", .value = long_x },
};

/// For each input and each argument position after the first (the first is
/// usually the subcommand), adds one variant per trap value. Variants whose
/// argv equals an existing input are skipped.
pub fn expand(arena: Allocator, inputs: []const Input) ![]Input {
    var out: std.ArrayList(Input) = .empty;
    try out.appendSlice(arena, inputs);
    for (inputs, 0..) |in, idx| {
        if (in.args.len < 2) continue;
        const base = in.name orelse try std.fmt.allocPrint(arena, "c{d:0>4}", .{idx + 1});
        for (1..in.args.len) |pos| {
            for (values) |v| {
                const args = try arena.dupe([]const u8, in.args);
                args[pos] = v.value;
                if (contains(out.items, args, in.stdin)) continue;
                var variant = in;
                variant.args = args;
                variant.name = try std.fmt.allocPrint(arena, "{s}~trap{d}-{s}", .{ base, pos, v.tag });
                try out.append(arena, variant);
            }
        }
    }
    return out.toOwnedSlice(arena);
}

fn contains(list: []const Input, args: []const []const u8, stdin: ?[]const u8) bool {
    outer: for (list) |in| {
        if (in.args.len != args.len) continue;
        for (in.args, args) |a, b| if (!std.mem.eql(u8, a, b)) continue :outer;
        const s1 = in.stdin orelse "";
        const s2 = stdin orelse "";
        if (std.mem.eql(u8, s1, s2)) return true;
    }
    return false;
}

test "expand is deterministic and skips duplicates" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = [_]Input{
        .{ .name = "up", .args = &.{ "upper", "hi" } },
        .{ .args = &.{ "upper", "" } },
        .{ .args = &.{"words"} },
    };
    const got = try expand(a, &inputs);
    // 3 originals + 11 traps for "up" minus the duplicate "empty". Every trap
    // of the second input is already present.
    try std.testing.expectEqual(@as(usize, 3 + 10), got.len);
    try std.testing.expectEqualStrings("up~trap1-sharp-s", got[3].name.?);
    try std.testing.expectEqualStrings("stra\u{df}e", got[3].args[1]);
    const again = try expand(a, &inputs);
    for (got, again) |x, y| try std.testing.expectEqualStrings(x.name orelse "", y.name orelse "");
}
