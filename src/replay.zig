//! `zig-anything app replay`: runs every recorded case against another build
//! and compares the results with the recording.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const case = @import("case.zig");
const normalize = @import("normalize.zig");
const pattern = @import("pattern.zig");
const record = @import("record.zig");
const runner = @import("runner.zig");
const appstate = @import("appstate.zig");
const effects = @import("effects.zig");

/// Effect kinds named in app.json.
pub fn configKinds(arena: Allocator, names: []const []const u8) ![]const effects.Kind {
    var out: std.ArrayList(effects.Kind) = .empty;
    for (names) |n| if (std.meta.stringToEnum(effects.Kind, n)) |k| try out.append(arena, k);
    return out.items;
}

pub const Options = struct {
    out_dir: []const u8,
    command: []const []const u8,
    only: []const []const u8 = &.{},
    timeout_ms: ?u64 = null,
    report_path: ?[]const u8 = null,
    /// Extra `KEY=VALUE` environment for every run (after the recorded env).
    extra_env: []const []const u8 = &.{},
    /// HTTP: the port the build listens on (default: the recorded one).
    port: ?u16 = null,
};

pub const Diff = struct {
    /// "exit", "stdout", "stderr", "file:<path>", "files".
    what: []const u8,
    line: usize = 0,
    expected: []const u8,
    actual: []const u8,
};

pub const CaseResult = struct {
    name: []const u8,
    args: []const []const u8,
    flaky: bool,
    pass: bool,
    diffs: []const Diff,
};

pub const Report = struct {
    schema: []const u8 = "zig-anything/replay@1",
    command: []const []const u8,
    total: usize,
    passed: usize,
    failed: usize,
    cases: []const CaseResult,
};

fn statusText(arena: Allocator, exit: ?u8, signal: ?[]const u8, timeout: bool) ![]const u8 {
    if (timeout) return "timeout";
    if (signal) |s| return std.fmt.allocPrint(arena, "signal {s}", .{s});
    if (exit) |e| return std.fmt.allocPrint(arena, "exit {d}", .{e});
    return "unknown";
}

/// Compares the effects of a run; a different number of messages is
/// reported first, as "effects:count".
pub fn compareEffects(arena: Allocator, set: *const normalize.Set, expected: []const u8, actual: []const u8, sandbox: []const u8, diffs: *std.ArrayList(Diff)) !void {
    const want = try effects.counts(arena, expected);
    const got = try effects.counts(arena, actual);
    if (!std.mem.eql(u8, want, got)) try diffs.append(arena, .{ .what = "effects:count", .expected = want, .actual = got });
    try compareOutput(arena, set, "effects", false, expected, actual, sandbox, diffs);
}

pub fn compareOutput(arena: Allocator, set: *const normalize.Set, what: []const u8, binary: bool, expected: []const u8, actual: []const u8, sandbox: []const u8, diffs: *std.ArrayList(Diff)) !void {
    return compareOutputTol(arena, set, what, binary, expected, actual, sandbox, 0, diffs);
}

/// compareOutput with numbers matching within `tol` (--float-tolerance).
pub fn compareOutputTol(arena: Allocator, set: *const normalize.Set, what: []const u8, binary: bool, expected: []const u8, actual: []const u8, sandbox: []const u8, tol: f64, diffs: *std.ArrayList(Diff)) !void {
    if (binary) {
        if (!std.mem.eql(u8, expected, actual)) try diffs.append(arena, .{
            .what = what,
            .expected = try std.fmt.allocPrint(arena, "{d} bytes (binary)", .{expected.len}),
            .actual = try std.fmt.allocPrint(arena, "{d} bytes{s}", .{ actual.len, if (pattern.isBinary(actual)) " (binary)" else "" }),
        });
        return;
    }
    const c = try record.canonical(arena, set, actual, sandbox);
    if (c.binary) {
        try diffs.append(arena, .{ .what = what, .expected = "text", .actual = "binary output" });
        return;
    }
    if (try pattern.match(arena, expected, c.text)) |m| {
        if (tol > 0 and try pattern.match(arena, expected, try appstate.alignNumbers(arena, expected, c.text, tol)) == null) return;
        try diffs.append(arena, .{ .what = what, .line = m.line, .expected = m.expected, .actual = m.actual });
    }
}

fn floatFormat(files: []const [2][]const u8, path: []const u8) ?[]const u8 {
    for (files) |f| if (std.mem.eql(u8, f[0], path)) return f[1];
    return null;
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

pub fn run(arena: Allocator, io: Io, parent_env: *const std.process.Environ.Map, opts: Options, log: *Io.Writer) !Report {
    const cwd = Io.Dir.cwd();
    const app_path = try std.fs.path.join(arena, &.{ opts.out_dir, "app.json" });
    const app_text = cwd.readFileAlloc(io, app_path, arena, .limited(16 << 20)) catch {
        try log.print("error: no recording at {s} (run `zig-anything app record` first)\n", .{app_path});
        return error.NoRecording;
    };
    const config = try std.json.parseFromSliceLeaky(case.AppConfig, arena, app_text, .{ .ignore_unknown_fields = true });

    var set = try normalize.Set.init(arena, config.normalizers);
    defer set.deinit(arena);

    const resolved = try record.resolveCommand(arena, io, opts.command);

    // Sorted case names.
    const cases_path = try std.fs.path.join(arena, &.{ opts.out_dir, case.cases_dir });
    var cases_dir = cwd.openDir(io, cases_path, .{ .iterate = true }) catch {
        try log.print("error: no cases in {s}\n", .{cases_path});
        return error.NoRecording;
    };
    defer cases_dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = cases_dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory) continue;
        if (opts.only.len > 0 and !contains(opts.only, e.name)) continue;
        try names.append(arena, try arena.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    var results: std.ArrayList(CaseResult) = .empty;
    var passed: usize = 0;
    const sinks = try record.startSinks(io, try configKinds(arena, config.effects), log);
    defer if (sinks) |s| s.stop();
    const sink_env: []const []const u8 = if (sinks) |s| try std.mem.concat(arena, []const u8, &.{ try s.env(arena), try appstate.effectEnv(arena, s, config.effect_env) }) else &.{};
    const tol = config.float_tolerance;
    if (config.http_port != null) {
        var cs: std.ArrayList(case.Case) = .empty;
        var bodies: std.ArrayList([]const u8) = .empty;
        var reqs: std.ArrayList(?[]const u8) = .empty;
        for (names.items) |name| {
            var dir = try cases_dir.openDir(io, name, .{});
            defer dir.close(io);
            const c = try std.json.parseFromSliceLeaky(case.Case, arena, try dir.readFileAlloc(io, "case.json", arena, .limited(16 << 20)), .{ .ignore_unknown_fields = true });
            try cs.append(arena, c);
            try bodies.append(arena, try dir.readFileAlloc(io, "stdout", arena, .limited(256 << 20)));
            try reqs.append(arena, if (c.stdin) try dir.readFileAlloc(io, "stdin", arena, .limited(256 << 20)) else null);
        }
        const rs = try @import("http.zig").replayHttp(arena, io, parent_env, opts, config, &set, cs.items, bodies.items, reqs.items, sinks, sink_env, log);
        for (rs) |r| {
            if (r.pass) passed += 1;
            try results.append(arena, r);
        }
    } else for (names.items) |name| {
        var dir = try cases_dir.openDir(io, name, .{});
        defer dir.close(io);
        const meta_text = try dir.readFileAlloc(io, "case.json", arena, .limited(16 << 20));
        const c = try std.json.parseFromSliceLeaky(case.Case, arena, meta_text, .{ .ignore_unknown_fields = true });

        const stdin: ?[]const u8 = if (c.stdin) try dir.readFileAlloc(io, "stdin", arena, .limited(256 << 20)) else null;
        var files_in: std.ArrayList([2][]const u8) = .empty;
        for (c.files_in) |p| {
            const data = try dir.readFileAlloc(io, try std.fs.path.join(arena, &.{ "in", p }), arena, .limited(256 << 20));
            try files_in.append(arena, .{ p, data });
        }

        const state_env = try std.mem.concat(arena, []const u8, &.{ config.env, c.env });
        if (config.db_reset) |cmd| _ = try appstate.shell(arena, io, parent_env, state_env, cmd, "--db-reset", log);
        const r = try runner.run(arena, io, .{
            .command = resolved.argv,
            .args = c.args,
            .env = try std.mem.concat(arena, []const u8, &.{ config.env, c.env, opts.extra_env, sink_env }),
            .stdin = stdin,
            .files_in = files_in.items,
            .timeout_ms = opts.timeout_ms orelse config.timeout_ms,
            .parent_env = parent_env,
        });
        const got_effects: []const u8 = if (sinks) |s| try s.take(arena) else "";

        var diffs: std.ArrayList(Diff) = .empty;
        const want_status = try statusText(arena, c.exit, c.signal, c.timeout);
        const got_status = try statusText(arena, r.exit, r.signal, r.timeout);
        if (!std.mem.eql(u8, want_status, got_status)) {
            try diffs.append(arena, .{ .what = "exit", .expected = want_status, .actual = got_status });
        }
        const want_out = try dir.readFileAlloc(io, "stdout", arena, .limited(256 << 20));
        const want_err = try dir.readFileAlloc(io, "stderr", arena, .limited(256 << 20));
        try compareOutputTol(arena, &set, "stdout", c.stdout_binary, want_out, r.stdout, r.sandbox, tol, &diffs);
        try compareOutputTol(arena, &set, "stderr", c.stderr_binary, want_err, r.stderr, r.sandbox, tol, &diffs);
        if (c.db) if (config.db_dump) |cmd| {
            const want_db = try dir.readFileAlloc(io, "db", arena, .limited(256 << 20));
            const got_db = try appstate.shell(arena, io, parent_env, state_env, cmd, "--db-dump", log);
            try compareOutputTol(arena, &set, "db", false, want_db, got_db, r.sandbox, tol, &diffs);
        };
        {
            const want_rm = try std.mem.join(arena, ", ", c.files_removed);
            const got_rm = try std.mem.join(arena, ", ", r.removed);
            if (!std.mem.eql(u8, want_rm, got_rm)) try diffs.append(arena, .{ .what = "files removed", .expected = if (want_rm.len > 0) want_rm else "none", .actual = if (got_rm.len > 0) got_rm else "none" });
        }

        if (c.effects) {
            const want_fx = try dir.readFileAlloc(io, "effects", arena, .limited(256 << 20));
            try compareEffects(arena, &set, want_fx, got_effects, r.sandbox, &diffs);
        }

        // Written files: same set of paths, then content.
        for (c.files_out) |p| {
            var found: ?runner.FileOut = null;
            for (r.files) |f| if (std.mem.eql(u8, f.path, p)) {
                found = f;
            };
            const what = try std.fmt.allocPrint(arena, "file:{s}", .{p});
            const f = found orelse {
                try diffs.append(arena, .{ .what = what, .expected = "file written", .actual = "file missing" });
                continue;
            };
            const want = try dir.readFileAlloc(io, try std.fs.path.join(arena, &.{ "out", p }), arena, .limited(256 << 20));
            if (floatFormat(config.float_files, p)) |fmt| {
                if (try appstate.compareFloatFile(arena, fmt, want, f.content, tol)) |why| try diffs.append(arena, .{ .what = what, .expected = "the recorded values", .actual = why });
                continue;
            }
            try compareOutputTol(arena, &set, what, contains(c.files_binary, p), want, f.content, r.sandbox, tol, &diffs);
        }
        for (r.files) |f| if (!contains(c.files_out, f.path)) {
            try diffs.append(arena, .{
                .what = try std.fmt.allocPrint(arena, "file:{s}", .{f.path}),
                .expected = "no file",
                .actual = "file written",
            });
        };

        const pass = diffs.items.len == 0;
        if (pass) passed += 1;
        try results.append(arena, .{ .name = c.name, .args = c.args, .flaky = c.flaky, .pass = pass, .diffs = diffs.items });
    }

    const report: Report = .{
        .command = opts.command,
        .total = results.items.len,
        .passed = passed,
        .failed = results.items.len - passed,
        .cases = results.items,
    };

    const report_path = opts.report_path orelse try std.fs.path.join(arena, &.{ opts.out_dir, "replay-report.md" });
    try cwd.writeFile(io, .{ .sub_path = report_path, .data = try renderMarkdown(arena, report) });
    return report;
}

/// Writes a deterministic Markdown report: no times, no sandbox paths.
pub fn renderMarkdown(arena: Allocator, report: Report) ![]u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("# zig-anything replay report\n\n");
    try w.writeAll("Command: `");
    for (report.command, 0..) |a, i| {
        if (i > 0) try w.writeByte(' ');
        try w.writeAll(a);
    }
    try w.writeAll("`\n\n");
    const pct: f64 = if (report.total == 0) 0 else @as(f64, @floatFromInt(report.passed)) * 100.0 / @as(f64, @floatFromInt(report.total));
    try w.print("| Total | Passed | Failed | Pass rate |\n|---:|---:|---:|---:|\n| {d} | {d} | {d} | {d:.1}% |\n\n", .{ report.total, report.passed, report.failed, pct });

    if (report.failed == 0) {
        try w.writeAll("All cases match the recording.\n");
        return aw.toOwnedSlice();
    }
    try w.writeAll("## Mismatches\n\n| Case | Args | Where | Expected | Actual |\n|---|---|---|---|---|\n");
    for (report.cases) |c| {
        if (c.pass) continue;
        for (c.diffs) |d| {
            try w.writeAll("| ");
            try cell(w, c.name);
            if (c.flaky) try w.writeAll(" (flaky)");
            try w.writeAll(" | ");
            for (c.args, 0..) |a, i| {
                if (i > 0) try w.writeByte(' ');
                try cell(w, a);
            }
            try w.writeAll(" | ");
            try cell(w, d.what);
            if (d.line > 0) try w.print(" line {d}", .{d.line});
            try w.writeAll(" | ");
            try cell(w, d.expected);
            try w.writeAll(" | ");
            try cell(w, d.actual);
            try w.writeAll(" |\n");
        }
    }
    return aw.toOwnedSlice();
}

/// Writes text safe for a Markdown table cell (first 120 bytes).
fn cell(w: *Io.Writer, s: []const u8) !void {
    const max = 120;
    var n: usize = 0;
    var view = std.unicode.Utf8View.init(s) catch {
        try w.print("<{d} bytes>", .{s.len});
        return;
    };
    var cps = view.iterator();
    while (cps.nextCodepointSlice()) |cp| {
        if (n >= max) {
            try w.writeAll("…");
            break;
        }
        n += cp.len;
        if (cp.len == 1) switch (cp[0]) {
            '|' => try w.writeAll("\\|"),
            '`' => try w.writeAll("\\`"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => try w.writeAll(cp),
        } else try w.writeAll(cp);
    }
    if (s.len == 0) try w.writeAll("∅");
}
