//! Output patterns: how a recorded output is stored and how a new output is
//! compared with it.
//!
//! Canonical form `canon(text)`, applied line by line before normalizers:
//!   * every `{{` becomes `{{lb}}`;
//!   * a line that is exactly `...` becomes `{{}}...`.
//! After that, normalizers insert `{{name}}` placeholders.
//!
//! A pattern is a canonical text with two wildcards added by `merge`:
//!   * `{{*}}` inside a line matches any text (also empty) in that line;
//!   * a line that is exactly `...` matches zero or more whole lines.
//! Every other byte must be equal to the canonical form of the new output.
//! `canon` never produces `{{*}}` or a bare `...` line, so a wildcard can only
//! come from `merge`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const wildcard = "{{*}}";
pub const any_lines = "...";

/// Escapes `{{` and bare `...` lines. Caller owns the result.
pub fn canon(gpa: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(gpa, '\n');
        first = false;
        if (std.mem.eql(u8, line, any_lines)) {
            try out.appendSlice(gpa, "{{}}...");
            continue;
        }
        var i: usize = 0;
        while (i < line.len) {
            if (i + 1 < line.len and line[i] == '{' and line[i + 1] == '{') {
                try out.appendSlice(gpa, "{{lb}}");
                i += 2;
            } else {
                try out.append(gpa, line[i]);
                i += 1;
            }
        }
    }
    return out.toOwnedSlice(gpa);
}

/// True when the output should be stored and compared as raw bytes.
pub fn isBinary(bytes: []const u8) bool {
    if (std.mem.indexOfScalar(u8, bytes, 0) != null) return true;
    return !std.unicode.utf8ValidateSlice(bytes);
}

fn splitLines(gpa: Allocator, text: []const u8) ![][]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(gpa, l);
    return lines.toOwnedSlice(gpa);
}

/// Builds one pattern from two canonical texts of the same case.
/// Equal texts give the text itself. Otherwise equal leading and trailing
/// lines stay; the middle becomes per-line `{{*}}` merges when both sides have
/// the same number of lines, or a single `...` line when they do not.
pub fn merge(gpa: Allocator, a: []const u8, b: []const u8) ![]u8 {
    if (std.mem.eql(u8, a, b)) return gpa.dupe(u8, a);
    const la = try splitLines(gpa, a);
    defer gpa.free(la);
    const lb = try splitLines(gpa, b);
    defer gpa.free(lb);

    var pre: usize = 0;
    while (pre < la.len and pre < lb.len and std.mem.eql(u8, la[pre], lb[pre])) pre += 1;
    var suf: usize = 0;
    while (suf < la.len - pre and suf < lb.len - pre and
        std.mem.eql(u8, la[la.len - 1 - suf], lb[lb.len - 1 - suf])) suf += 1;

    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(gpa);
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |o| gpa.free(o);
        owned.deinit(gpa);
    }

    try out.appendSlice(gpa, la[0..pre]);
    const mid_a = la[pre .. la.len - suf];
    const mid_b = lb[pre .. lb.len - suf];
    if (mid_a.len == mid_b.len) {
        for (mid_a, mid_b) |x, y| {
            const m = try mergeLine(gpa, x, y);
            try owned.append(gpa, m);
            try out.append(gpa, m);
        }
    } else {
        try out.append(gpa, any_lines);
    }
    try out.appendSlice(gpa, la[la.len - suf ..]);
    return std.mem.join(gpa, "\n", out.items);
}

/// Keeps the common prefix and suffix of two lines and puts `{{*}}` between.
/// The wildcard always covers whole tokens: `pid: 9600` and `pid: 9612` give
/// `pid: {{*}}`, not `pid: 96{{*}}`, so the pattern does not depend on which
/// two values the recording happened to see.
fn mergeLine(gpa: Allocator, x: []const u8, y: []const u8) ![]u8 {
    if (std.mem.eql(u8, x, y)) return gpa.dupe(u8, x);
    var pre: usize = 0;
    while (pre < x.len and pre < y.len and x[pre] == y[pre]) pre += 1;
    // Back off while the cut is inside a token of either line.
    while (pre > 0 and isToken(x[pre - 1]) and
        ((pre < x.len and isToken(x[pre])) or (pre < y.len and isToken(y[pre])))) pre -= 1;

    var suf: usize = 0;
    while (suf < x.len - pre and suf < y.len - pre and x[x.len - 1 - suf] == y[y.len - 1 - suf]) suf += 1;
    while (suf > 0) {
        const sx = x.len - suf;
        const sy = y.len - suf;
        if (!isToken(x[sx])) break;
        const inside = (sx > pre and isToken(x[sx - 1])) or (sy > pre and isToken(y[sy - 1]));
        if (!inside) break;
        suf -= 1;
    }
    return std.mem.concat(gpa, u8, &.{ x[0..pre], wildcard, x[x.len - suf ..] });
}

/// Token bytes: ASCII letters, digits, `_`, and every byte of a non-ASCII
/// UTF-8 sequence (so a cut never splits a code point).
fn isToken(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// Glob match of one line with `{{*}}` wildcards.
pub fn matchLine(pat: []const u8, line: []const u8) bool {
    var it = std.mem.splitSequence(u8, pat, wildcard);
    const first = it.next().?;
    if (!std.mem.startsWith(u8, line, first)) return false;
    var pos: usize = first.len;
    var piece = it.next() orelse return line.len == first.len;
    while (true) {
        const next = it.next();
        if (next == null) {
            // Last piece must sit at the end.
            return line.len - pos >= piece.len and std.mem.endsWith(u8, line, piece);
        }
        const idx = std.mem.indexOfPos(u8, line, pos, piece) orelse return false;
        pos = idx + piece.len;
        piece = next.?;
    }
}

pub const Mismatch = struct {
    /// 1-based line number in the actual output (0 when unknown).
    line: usize,
    expected: []const u8,
    actual: []const u8,
};

/// Compares a canonical, normalized actual text with a pattern.
/// Returns null on match. Slices in the result point into `pat` and `actual`.
pub fn match(gpa: Allocator, pat: []const u8, actual: []const u8) !?Mismatch {
    if (std.mem.eql(u8, pat, actual)) return null;
    const pl = try splitLines(gpa, pat);
    defer gpa.free(pl);
    const al = try splitLines(gpa, actual);
    defer gpa.free(al);

    // Split the pattern into rigid segments separated by `...` lines.
    var segs: std.ArrayList([]const []const u8) = .empty;
    defer segs.deinit(gpa);
    var start: usize = 0;
    for (pl, 0..) |l, i| {
        if (std.mem.eql(u8, l, any_lines)) {
            try segs.append(gpa, pl[start..i]);
            start = i + 1;
        }
    }
    try segs.append(gpa, pl[start..]);

    if (segs.items.len == 1) {
        // No `...`: line by line.
        const n = @max(pl.len, al.len);
        for (0..n) |i| {
            const e: []const u8 = if (i < pl.len) pl[i] else "<end of output>";
            const a: []const u8 = if (i < al.len) al[i] else "<end of output>";
            if (i >= pl.len or i >= al.len or !matchLine(pl[i], al[i]))
                return .{ .line = i + 1, .expected = e, .actual = a };
        }
        return null;
    }

    // First segment anchors at the start, last at the end; the ones between
    // take the earliest place that fits (optimal for rigid segments).
    const head = segs.items[0];
    const tail = segs.items[segs.items.len - 1];
    if (head.len + tail.len > al.len) {
        return .{ .line = 0, .expected = "(more lines)", .actual = "(output is too short)" };
    }
    for (head, 0..) |p, i| if (!matchLine(p, al[i]))
        return .{ .line = i + 1, .expected = p, .actual = al[i] };
    const tail_at = al.len - tail.len;
    for (tail, 0..) |p, i| if (!matchLine(p, al[tail_at + i]))
        return .{ .line = tail_at + i + 1, .expected = p, .actual = al[tail_at + i] };

    var pos: usize = head.len;
    for (segs.items[1 .. segs.items.len - 1]) |seg| {
        if (seg.len == 0) continue;
        var found: ?usize = null;
        var s = pos;
        while (s + seg.len <= tail_at) : (s += 1) {
            var ok = true;
            for (seg, 0..) |p, i| if (!matchLine(p, al[s + i])) {
                ok = false;
                break;
            };
            if (ok) {
                found = s;
                break;
            }
        }
        const f = found orelse return .{
            .line = pos + 1,
            .expected = seg[0],
            .actual = if (pos < al.len) al[pos] else "<end of output>",
        };
        pos = f + seg.len;
    }
    return null;
}

// ---------------------------------------------------------------- tests

const t = std.testing;

fn expectMerge(a: []const u8, b: []const u8, want: []const u8) !void {
    const got = try merge(t.allocator, a, b);
    defer t.allocator.free(got);
    try t.expectEqualStrings(want, got);
    // A merged pattern must match both inputs.
    try t.expect((try match(t.allocator, got, a)) == null);
    try t.expect((try match(t.allocator, got, b)) == null);
}

fn expectMatch(pat: []const u8, actual: []const u8, ok: bool) !void {
    const r = try match(t.allocator, pat, actual);
    try t.expectEqual(ok, r == null);
}

test "canon escapes braces and bare dots" {
    const got = try canon(t.allocator, "a {{x}} b\n...\n....\n");
    defer t.allocator.free(got);
    try t.expectEqualStrings("a {{lb}}x}} b\n{{}}...\n....\n", got);
}

test "canon output never contains a wildcard" {
    const got = try canon(t.allocator, "{{*}}\n{{{*}}}");
    defer t.allocator.free(got);
    try t.expect(std.mem.indexOf(u8, got, wildcard) == null);
}

test "merge equal" {
    try expectMerge("a\nb\n", "a\nb\n", "a\nb\n");
}

test "merge one changed token" {
    try expectMerge("pid: 123\nok\n", "pid: 98\nok\n", "pid: {{*}}\nok\n");
}

test "merge widens the wildcard to whole tokens" {
    try expectMerge("pid: 9600\n", "pid: 9612\n", "pid: {{*}}\n");
    try expectMerge("pid: 9600\n", "pid: 13300\n", "pid: {{*}}\n");
    try expectMerge("took 12ms total", "took 7ms total", "took {{*}} total");
    try expectMerge("a-1-b", "a-2-b", "a-{{*}}-b");
    try expectMerge("v=10.5;", "v=10.7;", "v=10.{{*}};");
}

test "merge keeps utf-8 sequences whole" {
    try expectMerge("x \xc3\x9f1", "x \xc3\xa42", "x {{*}}");
}

test "merge different line counts gives ..." {
    try expectMerge("head\n1\n2\ntail\n", "head\n1\ntail\n", "head\n1\n...\ntail\n");
    try expectMerge("head\nA\nB\ntail\n", "head\nC\ntail\n", "head\n...\ntail\n");
}

test "merge with empty side" {
    try expectMerge("", "x", "{{*}}");
    try expectMerge("a\n", "a\nb\nc\n", "a\n...\n");
}

test "matchLine globbing" {
    try t.expect(matchLine("abc", "abc"));
    try t.expect(!matchLine("abc", "abcd"));
    try t.expect(matchLine("{{*}}", ""));
    try t.expect(matchLine("{{*}}", "anything"));
    try t.expect(matchLine("a{{*}}c", "abbbc"));
    try t.expect(matchLine("a{{*}}c", "ac"));
    try t.expect(!matchLine("a{{*}}c", "ab"));
    try t.expect(matchLine("{{*}}x{{*}}y", "1x2y"));
    try t.expect(!matchLine("{{*}}x{{*}}y", "1y2x"));
    try t.expect(matchLine("ab{{*}}ba", "aba") == false);
    try t.expect(matchLine("ab{{*}}ba", "abba"));
}

test "match without dots" {
    try expectMatch("a\nb\n", "a\nb\n", true);
    try expectMatch("a\nb\n", "a\nb", false); // missing final newline
    try expectMatch("a\nb", "a\nb\n", false);
    try expectMatch("", "", true);
    try expectMatch("", "x", false);
    try expectMatch("x\r", "x", false); // CR is significant
}

test "match with dots" {
    try expectMatch("h\n...\nt\n", "h\nt\n", true);
    try expectMatch("h\n...\nt\n", "h\n1\n2\n3\nt\n", true);
    try expectMatch("h\n...\nt\n", "h\n1\n2\n3\nT\n", false);
    try expectMatch("...\n", "\n", true);
    try expectMatch("...", "", true);
    try expectMatch("...", "a\nb", true);
    try expectMatch("a\n...\nm\n...\nz", "a\n1\nm\n2\nz", true);
    try expectMatch("a\n...\nm\n...\nz", "a\n1\n2\nz", false);
    try expectMatch("a\n...\n...\nz", "a\nz", true);
    try expectMatch("a\n...\nb{{*}}\n...\nz", "a\nq\nbee\nr\nz", true);
}

test "mismatch report points at the first different line" {
    const r = (try match(t.allocator, "one\ntwo\nthree\n", "one\n2\nthree\n")).?;
    try t.expectEqual(@as(usize, 2), r.line);
    try t.expectEqualStrings("two", r.expected);
    try t.expectEqualStrings("2", r.actual);
}

test "binary detection" {
    try t.expect(!isBinary("hello\n"));
    try t.expect(!isBinary("\xc3\x9f"));
    try t.expect(isBinary("a\x00b"));
    try t.expect(isBinary("\xff\xfe"));
}
