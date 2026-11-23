//! Zig port of tests/fixtures/tcli/python/tcli.py.
//!
//! It follows the Python behavior on purpose, including details that differ
//! from "natural" Zig: floor division, Python `int()` parsing rules and
//! Python `str.split()` whitespace. Build with `bug = true` to get a version
//! with truncating division, which replay must catch.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const bug = @import("tcli_options").bug;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var out_buf: [4096]u8 = undefined;
    var out_fw: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_fw.interface;
    var err_buf: [1024]u8 = undefined;
    var err_fw: Io.File.Writer = .init(.stderr(), io, &err_buf);
    const err = &err_fw.interface;
    defer out.flush() catch {};
    defer err.flush() catch {};

    return run(arena, io, args[1..], out, err);
}

pub fn run(arena: Allocator, io: Io, argv: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (argv.len == 0) {
        try err.writeAll("usage: tcli <upper|len|div|words|copy|now> ...\n");
        return 2;
    }
    const cmd = argv[0];
    const rest = argv[1..];
    if (eql(cmd, "upper")) {
        for (rest, 0..) |a, i| {
            if (i > 0) try out.writeByte(' ');
            for (a) |c| try out.writeByte(std.ascii.toUpper(c));
        }
        try out.writeByte('\n');
        return 0;
    }
    if (eql(cmd, "len")) {
        if (rest.len != 1) {
            try err.writeAll("error: len needs one argument\n");
            return 2;
        }
        try out.print("{d}\n", .{codepointCount(rest[0])});
        return 0;
    }
    if (eql(cmd, "div")) {
        if (rest.len != 2) {
            try err.writeAll("error: div needs two arguments\n");
            return 2;
        }
        const a = pyInt(rest[0]) orelse return invalidInt(err);
        const b = pyInt(rest[1]) orelse return invalidInt(err);
        if (b == 0) {
            try err.writeAll("error: division by zero\n");
            return 2;
        }
        const q = if (bug) @divTrunc(a, b) else @divFloor(a, b);
        try out.print("{d}\n", .{q});
        return 0;
    }
    if (eql(cmd, "words")) {
        var in_buf: [4096]u8 = undefined;
        var in_r = Io.File.stdin().readerStreaming(io, &in_buf);
        const text = try in_r.interface.allocRemaining(arena, .unlimited);
        try words(arena, text, out);
        return 0;
    }
    if (eql(cmd, "copy")) {
        if (rest.len != 2) {
            try err.writeAll("error: copy needs two arguments\n");
            return 2;
        }
        const cwd = Io.Dir.cwd();
        const data = cwd.readFileAlloc(io, rest[0], arena, .unlimited) catch {
            try err.print("error: cannot read {s}\n", .{rest[0]});
            return 1;
        };
        cwd.writeFile(io, .{ .sub_path = rest[1], .data = data }) catch {
            try err.print("error: cannot write {s}\n", .{rest[1]});
            return 1;
        };
        try out.print("copied {d} bytes\n", .{data.len});
        return 0;
    }
    if (eql(cmd, "now")) {
        const ts = Io.Timestamp.now(io, .real);
        const us: i64 = @intCast(@divFloor(ts.nanoseconds, 1000));
        const secs: u64 = @intCast(@divFloor(us, 1_000_000));
        const frac: u64 = @intCast(@mod(us, 1_000_000));
        const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
        const yd = es.getEpochDay().calculateYearDay();
        const md = yd.calculateMonthDay();
        const ds = es.getDaySeconds();
        try out.print("time: {d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}+00:00\n", .{
            yd.year,              md.month.numeric(),      md.day_index + 1,
            ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
            frac,
        });
        const pid = if (builtin.os.tag == .linux) std.os.linux.getpid() else std.c.getpid();
        try out.print("pid: {d}\n", .{pid});
        return 0;
    }
    try err.print("error: unknown command: {s}\n", .{cmd});
    return 2;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn invalidInt(err: *Io.Writer) !u8 {
    try err.writeAll("error: invalid integer\n");
    return 2;
}

/// Python `len(str)` for an argv string: one per code point, and one per
/// byte that is not valid UTF-8 (surrogateescape).
fn codepointCount(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            i += 1;
            continue;
        };
        if (i + len <= s.len) {
            if (std.unicode.utf8Decode(s[i .. i + len])) |_| {
                i += len;
                continue;
            } else |_| {}
        }
        i += 1;
    }
    return n;
}

/// Python `int(s)` for base 10: surrounding whitespace, optional sign,
/// ASCII digits with single underscores between digits.
fn pyInt(raw: []const u8) ?i128 {
    const s = stripPySpace(raw);
    if (s.len == 0) return null;
    var i: usize = 0;
    var neg = false;
    if (s[0] == '+' or s[0] == '-') {
        neg = s[0] == '-';
        i = 1;
    }
    if (i == s.len) return null;
    var v: i128 = 0;
    var prev_digit = false;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '_') {
            if (!prev_digit or i + 1 >= s.len or !std.ascii.isDigit(s[i + 1])) return null;
            prev_digit = false;
            continue;
        }
        if (!std.ascii.isDigit(c)) return null;
        v = std.math.mul(i128, v, 10) catch return null;
        v = std.math.add(i128, v, c - '0') catch return null;
        prev_digit = true;
    }
    return if (neg) -v else v;
}

/// Code points that Python's `str.isspace()` accepts.
fn isPySpace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0d, 0x1c...0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

fn stripPySpace(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < end) {
        const n = std.unicode.utf8ByteSequenceLength(s[start]) catch break;
        if (start + n > end) break;
        const cp = std.unicode.utf8Decode(s[start .. start + n]) catch break;
        if (!isPySpace(cp)) break;
        start += n;
    }
    while (end > start) {
        var b = end - 1;
        while (b > start and s[b] & 0xC0 == 0x80) b -= 1;
        const cp = std.unicode.utf8Decode(s[b..end]) catch break;
        if (!isPySpace(cp)) break;
        end = b;
    }
    return s[start..end];
}

const Count = struct { word: []const u8, n: usize };

fn words(arena: Allocator, text: []const u8, out: *Io.Writer) !void {
    var counts: std.StringArrayHashMapUnmanaged(usize) = .empty;
    var i: usize = 0;
    var word_start: ?usize = null;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(text.len, i + n);
        const cp = std.unicode.utf8Decode(text[i..end]) catch 0xfffd;
        if (isPySpace(cp)) {
            if (word_start) |ws| try bump(arena, &counts, text[ws..i]);
            word_start = null;
        } else if (word_start == null) {
            word_start = i;
        }
        i = end;
    }
    if (word_start) |ws| try bump(arena, &counts, text[ws..]);

    var list: std.ArrayList(Count) = .empty;
    var it = counts.iterator();
    while (it.next()) |e| try list.append(arena, .{ .word = e.key_ptr.*, .n = e.value_ptr.* });
    std.mem.sort(Count, list.items, {}, struct {
        fn lt(_: void, a: Count, b: Count) bool {
            if (a.n != b.n) return a.n > b.n;
            return std.mem.lessThan(u8, a.word, b.word);
        }
    }.lt);
    for (list.items) |c| try out.print("{d} {s}\n", .{ c.n, c.word });
}

fn bump(arena: Allocator, counts: *std.StringArrayHashMapUnmanaged(usize), w: []const u8) !void {
    const gop = try counts.getOrPut(arena, w);
    if (!gop.found_existing) gop.value_ptr.* = 0;
    gop.value_ptr.* += 1;
}

test "pyInt follows Python int()" {
    try std.testing.expectEqual(@as(?i128, 42), pyInt(" 42 "));
    try std.testing.expectEqual(@as(?i128, 0), pyInt("-0"));
    try std.testing.expectEqual(@as(?i128, 1000), pyInt("1_000"));
    try std.testing.expectEqual(@as(?i128, -7), pyInt("\u{3000}-7\n"));
    try std.testing.expect(pyInt("1__0") == null);
    try std.testing.expect(pyInt("_1") == null);
    try std.testing.expect(pyInt("1_") == null);
    try std.testing.expect(pyInt("NaN") == null);
    try std.testing.expect(pyInt("1e309") == null);
    try std.testing.expect(pyInt("") == null);
    try std.testing.expect(pyInt("+") == null);
}

test "codepointCount" {
    try std.testing.expectEqual(@as(usize, 6), codepointCount("stra\u{df}e"));
    try std.testing.expectEqual(@as(usize, 4), codepointCount("hi \u{1f600}"));
    try std.testing.expectEqual(@as(usize, 2), codepointCount("\xff\xfe"));
}
