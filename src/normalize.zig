//! Output normalizers.
//!
//! A normalizer replaces every match of a regex with the placeholder
//! `{{name}}`. Record and replay apply the same normalizers in the same
//! order, so values that change from run to run (timestamps, UUIDs, sandbox
//! paths) compare equal.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Regex = @import("regex.zig").Regex;

pub const Spec = struct {
    name: []const u8,
    regex: []const u8,
};

/// Built-in normalizers. `default_on` ones apply unless the user passes
/// `--no-default-normalizers`. The others apply when named with
/// `--normalize <name>`.
pub const builtins = [_]struct { spec: Spec, default_on: bool }{
    .{ .spec = .{
        .name = "timestamp",
        .regex = "\\d{4}-\\d{2}-\\d{2}[T ]\\d{2}:\\d{2}:\\d{2}(?:[.,]\\d+)?(?:Z|[+-]\\d{2}:?\\d{2})?",
    }, .default_on = true },
    .{ .spec = .{
        .name = "uuid",
        .regex = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}",
    }, .default_on = true },
    .{ .spec = .{
        .name = "epoch",
        .regex = "\\b1\\d{9}(?:\\d{3})?\\b",
    }, .default_on = false },
    .{ .spec = .{
        .name = "hexaddr",
        .regex = "0x[0-9a-fA-F]{6,16}",
    }, .default_on = false },
};

pub fn findBuiltin(name: []const u8) ?Spec {
    for (builtins) |b| if (std.mem.eql(u8, b.spec.name, name)) return b.spec;
    return null;
}

/// A placeholder name must be `[a-z0-9_-]+` and must not be a reserved word
/// of the pattern syntax.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 40) return false;
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) return false;
    }
    return !std.mem.eql(u8, name, "lb") and !std.mem.eql(u8, name, "tmpdir");
}

/// Parses `name` (a built-in) or `name=regex`.
pub fn parseSpec(arg: []const u8) error{ InvalidNormalizer, UnknownNormalizer }!Spec {
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
        const name = arg[0..eq];
        if (!validName(name)) return error.InvalidNormalizer;
        return .{ .name = name, .regex = arg[eq + 1 ..] };
    }
    return findBuiltin(arg) orelse error.UnknownNormalizer;
}

pub const Set = struct {
    names: []const []const u8,
    regexes: []Regex,

    pub fn init(gpa: Allocator, specs: []const Spec) !Set {
        const names = try gpa.alloc([]const u8, specs.len);
        errdefer gpa.free(names);
        const regexes = try gpa.alloc(Regex, specs.len);
        var n: usize = 0;
        errdefer {
            for (regexes[0..n]) |*r| r.deinit(gpa);
            gpa.free(regexes);
        }
        for (specs, 0..) |s, i| {
            names[i] = s.name;
            regexes[i] = try Regex.compile(gpa, s.regex);
            n += 1;
        }
        return .{ .names = names, .regexes = regexes };
    }

    pub fn deinit(self: *Set, gpa: Allocator) void {
        for (self.regexes) |*r| r.deinit(gpa);
        gpa.free(self.regexes);
        gpa.free(self.names);
        self.* = undefined;
    }

    /// Replaces the sandbox path with `{{tmpdir}}`, then applies each regex
    /// in order. Caller owns the result.
    pub fn apply(self: *const Set, gpa: Allocator, text: []const u8, sandbox: ?[]const u8) ![]u8 {
        var cur: []u8 = try gpa.dupe(u8, text);
        if (sandbox) |sb| if (sb.len > 0) {
            const next = try std.mem.replaceOwned(u8, gpa, cur, sb, "{{tmpdir}}");
            gpa.free(cur);
            cur = next;
        };
        for (self.regexes, self.names) |*re, name| {
            const next = try replaceAll(gpa, re, cur, name);
            gpa.free(cur);
            cur = next;
        }
        return cur;
    }
};

fn replaceAll(gpa: Allocator, re: *const Regex, text: []const u8, name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (pos <= text.len) {
        const span = (try re.find(gpa, text, pos)) orelse break;
        try out.appendSlice(gpa, text[pos..span.start]);
        try out.print(gpa, "{{{{{s}}}}}", .{name});
        if (span.end == span.start) {
            // Empty match: copy one byte and move on so the loop ends.
            if (span.end < text.len) try out.append(gpa, text[span.end]);
            pos = span.end + 1;
        } else {
            pos = span.end;
        }
    }
    if (pos < text.len) try out.appendSlice(gpa, text[pos..]);
    return out.toOwnedSlice(gpa);
}

test "default normalizers replace timestamps, uuids and the sandbox" {
    const gpa = std.testing.allocator;
    var specs: std.ArrayList(Spec) = .empty;
    defer specs.deinit(gpa);
    for (builtins) |b| if (b.default_on) try specs.append(gpa, b.spec);
    var set = try Set.init(gpa, specs.items);
    defer set.deinit(gpa);

    const out = try set.apply(gpa,
        \\at 2026-11-23T03:04:05.123456+00:00 id 123e4567-e89b-12d3-a456-426614174000
        \\wrote /tmp/za-abc/out.txt
    , "/tmp/za-abc");
    defer gpa.free(out);
    try std.testing.expectEqualStrings(
        \\at {{timestamp}} id {{uuid}}
        \\wrote {{tmpdir}}/out.txt
    , out);
}

test "custom normalizer spec" {
    const s = try parseSpec("pid=pid \\d+");
    try std.testing.expectEqualStrings("pid", s.name);
    try std.testing.expectEqualStrings("pid \\d+", s.regex);
    try std.testing.expectError(error.InvalidNormalizer, parseSpec("Bad=x"));
    try std.testing.expectError(error.InvalidNormalizer, parseSpec("lb=x"));
    try std.testing.expectError(error.UnknownNormalizer, parseSpec("nosuch"));
    try std.testing.expectEqualStrings("epoch", (try parseSpec("epoch")).name);
}
