//! App mode state beyond stdout: project files a case starts from
//! (--fresh), a database reset and dump around each case (--db-reset,
//! --db-dump), numbers compared within a tolerance (--float-tolerance,
//! --float-file) and sink addresses in the app's own settings (--effect-env).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const exec = @import("exec.zig");
const effects = @import("effects.zig");

/// Files under each `--fresh` path (a file or a folder of the project), as
/// [path, content] with the path as given (relative to the project root).
/// Each case's sandbox starts with them.
pub fn loadFresh(arena: Allocator, io: Io, paths: []const []const u8) ![]const [2][]const u8 {
    const cwd = Io.Dir.cwd();
    var out: std.ArrayList([2][]const u8) = .empty;
    for (paths) |p0| {
        const p = std.mem.trimEnd(u8, p0, "/");
        if (std.fs.path.isAbsolute(p) or std.mem.indexOf(u8, p, "..") != null) return error.FreshPathOutsideProject;
        const st = cwd.statFile(io, p, .{}) catch return error.FreshPathMissing;
        if (st.kind == .directory) {
            var dir = try cwd.openDir(io, p, .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(arena);
            defer walker.deinit();
            while (try walker.next(io)) |e| {
                if (e.kind != .file) continue;
                const data = try e.dir.readFileAlloc(io, e.basename, arena, .limited(64 << 20));
                try out.append(arena, .{ try std.fs.path.join(arena, &.{ p, e.path }), data });
            }
        } else {
            try out.append(arena, .{ p, try cwd.readFileAlloc(io, p, arena, .limited(64 << 20)) });
        }
    }
    std.mem.sort([2][]const u8, out.items, {}, struct {
        fn lt(_: void, a: [2][]const u8, b: [2][]const u8) bool {
            return std.mem.lessThan(u8, a[0], b[0]);
        }
    }.lt);
    return out.items;
}

/// The fresh files a case starts from, then the case's own input files
/// (which win for the same path).
pub fn mergeFiles(arena: Allocator, fresh: []const [2][]const u8, own: []const [2][]const u8) ![]const [2][]const u8 {
    if (fresh.len == 0) return own;
    var out: std.ArrayList([2][]const u8) = .empty;
    for (fresh) |f| {
        var shadowed = false;
        for (own) |o| if (std.mem.eql(u8, o[0], f[0])) {
            shadowed = true;
        };
        if (!shadowed) try out.append(arena, f);
    }
    try out.appendSlice(arena, own);
    return out.items;
}

/// Runs `sh -c command` in the project root with the app's environment.
/// Returns stdout; a failing command is an error (its stderr goes to `log`).
pub fn shell(arena: Allocator, io: Io, parent_env: *const std.process.Environ.Map, env: []const []const u8, command: []const u8, what: []const u8, log: *Io.Writer) ![]const u8 {
    var kv: std.ArrayList([2][]const u8) = .empty;
    for (env) |e| {
        const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
        try kv.append(arena, .{ e[0..eq], e[eq + 1 ..] });
    }
    const r = try exec.run(arena, io, parent_env, .{ .argv = &.{ "sh", "-c", command }, .env = kv.items, .timeout_ms = 120_000 });
    if (!r.ok()) {
        try log.print("error: {s} command failed: {s}\n{s}", .{ what, command, r.stderr });
        return error.Reported;
    }
    return r.stdout;
}

/// `VAR=http-url`, `VAR=smtp-host`, `VAR=smtp-port`, `VAR=smtp-url`: the
/// effect kind each one needs.
pub fn effectEnvKind(spec: []const u8) ?effects.Kind {
    const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return null;
    const k = spec[eq + 1 ..];
    if (std.mem.eql(u8, k, "http-url")) return .http;
    if (std.mem.eql(u8, k, "smtp-host") or std.mem.eql(u8, k, "smtp-port") or std.mem.eql(u8, k, "smtp-url")) return .smtp;
    return null;
}

/// The environment entries that point the app's own settings at the sinks.
pub fn effectEnv(arena: Allocator, sinks: ?*effects.Sinks, specs: []const []const u8) ![]const []const u8 {
    const s = sinks orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (specs) |spec| {
        const eq = std.mem.indexOfScalar(u8, spec, '=') orelse continue;
        const name = spec[0..eq];
        const k = spec[eq + 1 ..];
        const port = s.portOf(effectEnvKind(spec) orelse continue) orelse continue;
        const v = if (std.mem.eql(u8, k, "http-url"))
            try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{port})
        else if (std.mem.eql(u8, k, "smtp-host"))
            "127.0.0.1"
        else if (std.mem.eql(u8, k, "smtp-port"))
            try std.fmt.allocPrint(arena, "{d}", .{port})
        else
            try std.fmt.allocPrint(arena, "smtp://127.0.0.1:{d}", .{port});
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ name, v }));
    }
    return out.items;
}

/// True when |a - b| <= tol * max(|a|, |b|), or <= tol when both are below 1.
pub fn close(a: f64, b: f64, tol: f64) bool {
    if (a == b) return true;
    if (std.math.isNan(a) and std.math.isNan(b)) return true;
    const scale = @max(@abs(a), @abs(b));
    return @abs(a - b) <= tol * @max(scale, 1.0);
}

/// A number token at `i` (optional sign, digits, fraction, exponent), or 0.
fn numberLen(s: []const u8, i: usize) usize {
    var j = i;
    if (j < s.len and (s[j] == '-' or s[j] == '+')) j += 1;
    const ds = j;
    while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
    if (j < s.len and s[j] == '.') {
        j += 1;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
    }
    if (j == ds or (j == ds + 1 and s[ds] == '.')) return 0;
    if (j < s.len and (s[j] == 'e' or s[j] == 'E')) {
        var k = j + 1;
        if (k < s.len and (s[k] == '-' or s[k] == '+')) k += 1;
        const es = k;
        while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
        if (k > es) j = k;
    }
    return j - i;
}

/// `actual` with every number that is within `tol` of the number at the same
/// place in `expected` replaced by the expected text, so a pattern match
/// accepts it. Text between the numbers is left as it is.
pub fn alignNumbers(arena: Allocator, expected: []const u8, actual: []const u8, tol: f64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var j: usize = 0;
    while (j < actual.len) {
        const nb = numberLen(actual, j);
        const prev_ok = j == 0 or !(std.ascii.isAlphanumeric(actual[j - 1]) or actual[j - 1] == '.');
        if (nb > 0 and prev_ok) {
            // Find the next number in expected from i.
            var ei = i;
            var en: usize = 0;
            while (ei < expected.len) : (ei += 1) {
                const pe = ei == 0 or !(std.ascii.isAlphanumeric(expected[ei - 1]) or expected[ei - 1] == '.');
                en = if (pe) numberLen(expected, ei) else 0;
                if (en > 0) break;
            }
            if (en > 0) {
                const a = std.fmt.parseFloat(f64, actual[j .. j + nb]) catch null;
                const e = std.fmt.parseFloat(f64, expected[ei .. ei + en]) catch null;
                if (a != null and e != null and close(a.?, e.?, tol)) {
                    try out.appendSlice(arena, expected[ei .. ei + en]);
                } else try out.appendSlice(arena, actual[j .. j + nb]);
                i = ei + en;
                j += nb;
                continue;
            }
        }
        try out.append(arena, actual[j]);
        j += 1;
    }
    return out.items;
}

/// Compares two raw float files (`f32le` or `f64le`) value by value.
/// Returns null when they match, else a description of the first difference.
pub fn compareFloatFile(arena: Allocator, format: []const u8, expected: []const u8, actual: []const u8, tol: f64) !?[]const u8 {
    const size: usize = if (std.mem.eql(u8, format, "f32le")) 4 else 8;
    if (expected.len % size != 0 or actual.len % size != 0) return try std.fmt.allocPrint(arena, "not a whole number of {s} values", .{format});
    if (expected.len != actual.len) return try std.fmt.allocPrint(arena, "{d} values, expected {d}", .{ actual.len / size, expected.len / size });
    var k: usize = 0;
    while (k < expected.len) : (k += size) {
        const e: f64, const a: f64 = if (size == 4) .{
            @as(f32, @bitCast(std.mem.readInt(u32, expected[k..][0..4], .little))),
            @as(f32, @bitCast(std.mem.readInt(u32, actual[k..][0..4], .little))),
        } else .{
            @bitCast(std.mem.readInt(u64, expected[k..][0..8], .little)),
            @bitCast(std.mem.readInt(u64, actual[k..][0..8], .little)),
        };
        if (!close(e, a, tol)) return try std.fmt.allocPrint(arena, "value {d}: {d}, expected {d}", .{ k / size, a, e });
    }
    return null;
}

test "numbers within a tolerance" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("x=0.30000000000000004 y=2", try alignNumbers(a, "x=0.30000000000000004 y=2", "x=0.3 y=2", 1e-9));
    try std.testing.expectEqualStrings("x=0.31 v2", try alignNumbers(a, "x=0.3 v2", "x=0.31 v2", 1e-9));
    try std.testing.expect(close(1e-12, 0, 1e-9));
    try std.testing.expect(!close(1.0, 1.1, 1e-3));
    const e = std.mem.sliceAsBytes(&[_]f64{ 1.0, 2.0 });
    const g = std.mem.sliceAsBytes(&[_]f64{ 1.0, 2.0000000001 });
    try std.testing.expect((try compareFloatFile(a, "f64le", e, g, 1e-9)) == null);
    try std.testing.expect((try compareFloatFile(a, "f64le", e, g, 0)) != null);
}
