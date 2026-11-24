//! Quality commands for units: gate, fuzz, bench, report.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const exec = @import("exec.zig");
const lang_mod = @import("lang.zig");
const Lang = lang_mod.Lang;
const scaffold = @import("scaffold.zig");
const unit_mod = @import("unit.zig");
const Unit = unit_mod.Unit;
const unitcmd = @import("unitcmd.zig");
const Ctx = unitcmd.Ctx;
const value = @import("value.zig");

// ------------------------------------------------------------ port.zig scan

pub const Finding = struct {
    line: u32,
    rule: []const u8,
    detail: []const u8,
};

pub const Scan = struct {
    /// `pub fn` / `pub export fn` names.
    functions: []const []const u8,
    /// `error.Name` literals.
    errors: []const []const u8,
    findings: []const Finding,
};

const forbidden_builtins = [_][]const u8{ "@ptrCast", "@intFromPtr", "@ptrFromInt", "@alignCast", "@constCast", "@panic" };

fn lineAt(src: []const u8, pos: usize) u32 {
    return @intCast(std.mem.count(u8, src[0..pos], "\n") + 1);
}

/// Text of line `n` (1-based).
fn lineText(src: []const u8, n: u32) []const u8 {
    var it = std.mem.splitScalar(u8, src, '\n');
    var i: u32 = 1;
    while (it.next()) |l| : (i += 1) if (i == n) return l;
    return "";
}

/// An `// INFALLIBLE: reason` comment on the same or the previous line
/// allows one forbidden construct.
fn allowed(src: []const u8, line: u32) bool {
    if (std.mem.indexOf(u8, lineText(src, line), "// INFALLIBLE:") != null) return true;
    return line > 1 and std.mem.indexOf(u8, lineText(src, line - 1), "// INFALLIBLE:") != null;
}

/// Scans port.zig with the Zig tokenizer (comments and strings never match).
/// A class case's ok value is the list of its steps: true when one of them
/// is {"err": {"type": want}}.
fn scriptRaises(v: std.json.Value, want: []const u8) bool {
    if (v != .array) return false;
    for (v.array.items) |step| {
        if (step != .object or step.object.count() != 1) continue;
        const e = step.object.get("err") orelse continue;
        if (e != .object) continue;
        const t = e.object.get("type") orelse continue;
        if (t == .string and std.mem.eql(u8, t.string, want)) return true;
    }
    return false;
}

pub fn scanPort(arena: Allocator, src_raw: []const u8) !Scan {
    const src = try arena.dupeSentinel(u8, src_raw, 0);
    var tz: std.zig.Tokenizer = .init(src);
    var funcs: std.ArrayList([]const u8) = .empty;
    var errs: std.ArrayList([]const u8) = .empty;
    var findings: std.ArrayList(Finding) = .empty;
    var prev: [3]std.zig.Token.Tag = .{ .invalid, .invalid, .invalid };
    var prev_text: []const u8 = "";
    while (true) {
        const tok = tz.next();
        if (tok.tag == .eof) break;
        const text = src[tok.loc.start..tok.loc.end];
        const line = lineAt(src, tok.loc.start);
        switch (tok.tag) {
            .builtin => for (forbidden_builtins) |b| if (std.mem.eql(u8, text, b) and !allowed(src, line)) {
                try findings.append(arena, .{ .line = line, .rule = "unsafe", .detail = try std.fmt.allocPrint(arena, "{s} in port.zig (the bridge owns unsafe code; add `// INFALLIBLE: reason` if it cannot fail)", .{text}) });
            },
            .keyword_unreachable => if (!allowed(src, line)) {
                try findings.append(arena, .{ .line = line, .rule = "unsafe", .detail = "unreachable in port.zig (return an error instead, or add `// INFALLIBLE: reason`)" });
            },
            .identifier => {
                // @"Get-Slug": the name inside the quotes.
                const text_id = if (std.mem.startsWith(u8, text, "@\"") and text.len >= 3) text[2 .. text.len - 1] else text;
                if (prev[0] == .keyword_fn and (prev[1] == .keyword_pub or (prev[1] == .keyword_export and prev[2] == .keyword_pub))) {
                    try funcs.append(arena, text_id);
                }
                // `pub const Name = struct`: a ported class.
                if (prev[0] == .keyword_const and prev[1] == .keyword_pub) try funcs.append(arena, text_id);
                if (prev[0] == .period and std.mem.eql(u8, prev_text, "error")) {
                    if (std.mem.eql(u8, text, "NotImplementedError")) {
                        try findings.append(arena, .{ .line = line, .rule = "unimplemented", .detail = "error.NotImplementedError: function not ported yet" });
                    } else {
                        var dup = false;
                        for (errs.items) |e| if (std.mem.eql(u8, e, text)) {
                            dup = true;
                        };
                        if (!dup) try errs.append(arena, text);
                    }
                }
            },
            .string_literal => if (std.mem.eql(u8, text, "\"not ported yet\"")) {
                try findings.append(arena, .{ .line = line, .rule = "unimplemented", .detail = "\"not ported yet\" stub left in port.zig" });
            },
            else => {},
        }
        if (tok.tag == .keyword_error) prev_text = "error" else if (tok.tag != .period) prev_text = text;
        // Copy first: assigning `.{ tok.tag, prev[0], prev[1] }` straight to
        // `prev` would overwrite prev[0] before it is read.
        const shifted: [3]std.zig.Token.Tag = .{ tok.tag, prev[0], prev[1] };
        prev = shifted;
    }
    return .{ .functions = funcs.items, .errors = errs.items, .findings = findings.items };
}

// ------------------------------------------------------------ gate

pub const Rule = struct {
    name: []const u8,
    pass: bool,
    detail: []const u8 = "",
};

pub fn cmdGate(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try unitcmd.parseArgs(ctx, args, &.{}, &.{"json"});
    if (a.positional.len != 1) return error.Usage;
    const lu = try unitcmd.loadUnit(ctx, a.positional[0]);
    const u = lu.unit;
    const cwd = Io.Dir.cwd();
    var rules: std.ArrayList(Rule) = .empty;
    const port_path = try std.fs.path.join(ctx.arena, &.{ u.port_dir, "src", "port.zig" });
    const src = cwd.readFileAlloc(ctx.io, port_path, ctx.arena, .limited(64 << 20)) catch {
        try ctx.err.print("error: no {s}\n", .{port_path});
        return 2;
    };

    // 1. formatting
    {
        const r = try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ unitcmd.zigExe(ctx.env), "fmt", "--check", port_path } });
        try rules.append(ctx.arena, .{ .name = "fmt", .pass = r.ok(), .detail = if (r.ok()) "" else "run `zig fmt` on port.zig" });
    }
    // 2-3. unsafe constructs, stubs, API
    const scan = try scanPort(ctx.arena, src);
    {
        var unsafe: std.ArrayList(u8) = .empty;
        var unimpl: std.ArrayList(u8) = .empty;
        for (scan.findings) |f| {
            const dst = if (std.mem.eql(u8, f.rule, "unsafe")) &unsafe else &unimpl;
            if (dst.items.len > 0) try dst.appendSlice(ctx.arena, "; ");
            try dst.print(ctx.arena, "port.zig:{d} {s}", .{ f.line, f.detail });
        }
        try rules.append(ctx.arena, .{ .name = "no-unsafe", .pass = unsafe.items.len == 0, .detail = unsafe.items });
        try rules.append(ctx.arena, .{ .name = "implemented", .pass = unimpl.items.len == 0, .detail = unimpl.items });
        var missing: std.ArrayList(u8) = .empty;
        for (u.functions) |f| {
            var found = false;
            for (scan.functions) |g| if (std.mem.eql(u8, f.name, g)) {
                found = true;
            };
            if (!found) {
                if (missing.items.len > 0) try missing.appendSlice(ctx.arena, ", ");
                try missing.appendSlice(ctx.arena, f.name);
            }
        }
        try rules.append(ctx.arena, .{ .name = "api", .pass = missing.items.len == 0, .detail = if (missing.items.len == 0) "" else try std.fmt.allocPrint(ctx.arena, "missing pub fn: {s}", .{missing.items}) });
    }
    // 4. port tests
    {
        const r = try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ unitcmd.zigExe(ctx.env), "build", "test" }, .cwd = u.port_dir });
        try rules.append(ctx.arena, .{ .name = "tests", .pass = r.ok(), .detail = if (r.ok()) "" else firstLines(r.stderr, 3) });
    }
    // 5. ReleaseSafe build
    const built = try unitcmd.buildPort(ctx, u, lu.lang, unitcmd.optimizeFor(u, "ReleaseSafe"));
    try rules.append(ctx.arena, .{ .name = "build", .pass = built, .detail = if (built) "" else "zig build -Doptimize=ReleaseSafe failed" });
    // 6. recording fresh + behavior
    const st = try unitcmd.staleness(ctx, u);
    try rules.append(ctx.arena, .{ .name = "fresh-recording", .pass = st == .fresh, .detail = switch (st) {
        .fresh => "",
        .stale => "source changed since record",
        .unrecorded => "no recording",
    } });
    var cases: []const unit_mod.Case = &.{};
    if (st != .unrecorded) cases = unit_mod.readCases(ctx.arena, ctx.io, lu.paths.cases) catch &.{};
    if (built and cases.len > 0) {
        const res = try unitcmd.diffCases(ctx, u, lu.lang, lu.paths.unit_json, cases, try unitcmd.compareOptions(u, a));
        try unitcmd.writeDiffJson(ctx, u, lu.paths.diff, res);
        try rules.append(ctx.arena, .{ .name = "behavior", .pass = res.mismatches.len == 0 and res.total > 0, .detail = try std.fmt.allocPrint(ctx.arena, "{d}/{d} cases match", .{ res.passed, res.total }) });
    } else {
        try rules.append(ctx.arena, .{ .name = "behavior", .pass = false, .detail = "not checked (no build or no cases)" });
    }
    // 7. every error the port can return has a recorded case
    {
        var untested: std.ArrayList(u8) = .empty;
        for (scan.errors) |e| {
            if (std.mem.eql(u8, e, "OutOfMemory")) continue;
            // Go records errors as "error" (returned) and "panic"; ports name
            // them error.GoError and error.GoPanic.
            const want: []const u8 = if (lu.lang == .go and std.mem.eql(u8, e, "GoError"))
                "error"
            else if (lu.lang == .go and std.mem.eql(u8, e, "GoPanic"))
                "panic"
            else
                e;
            var seen = false;
            for (cases) |c| {
                if (c.outcome == .err and std.mem.eql(u8, c.outcome.err.type, want)) seen = true;
                if (c.outcome == .ok and scriptRaises(c.outcome.ok, want)) seen = true;
            }
            if (!seen) {
                if (untested.items.len > 0) try untested.appendSlice(ctx.arena, ", ");
                try untested.appendSlice(ctx.arena, e);
            }
        }
        try rules.append(ctx.arena, .{ .name = "error-paths", .pass = untested.items.len == 0, .detail = if (untested.items.len == 0) "" else try std.fmt.allocPrint(ctx.arena, "no recorded case raises: {s} (add inputs with --inputs or run fuzz --keep)", .{untested.items}) });
    }

    var all = true;
    for (rules.items) |r| all = all and r.pass;
    const gate_path = try std.fs.path.join(ctx.arena, &.{ lu.paths.dir, "gate.json" });
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(.{ .schema = "zig-anything/gate@1", .unit = u.name, .source_sha256 = u.source_sha256, .pass = all, .rules = rules.items }, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.writeByte('\n');
    try cwd.writeFile(ctx.io, .{ .sub_path = gate_path, .data = aw.written() });

    if (a.has("json")) {
        try ctx.out.writeAll(aw.written());
    } else {
        for (rules.items) |r| {
            try ctx.out.print("{s} {s}", .{ if (r.pass) "PASS" else "FAIL", r.name });
            if (r.detail.len > 0) try ctx.out.print(": {s}", .{r.detail});
            try ctx.out.writeByte('\n');
        }
        try ctx.out.print("gate {s}: {s}\n", .{ u.name, if (all) "passed" else "failed" });
    }
    return if (all) 0 else 1;
}

fn firstLines(s: []const u8, n: usize) []const u8 {
    var end: usize = 0;
    var count: usize = 0;
    while (end < s.len and count < n) : (end += 1) {
        if (s[end] == '\n') count += 1;
    }
    return std.mem.trimEnd(u8, s[0..end], "\n");
}

// ------------------------------------------------------------ fuzz

pub fn cmdFuzz(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try unitcmd.parseArgs(ctx, args, &.{ "cases", "seed", "time", "max" }, &.{ "keep", "no-build", "json" });
    if (a.positional.len != 1) return error.Usage;
    const lu = try unitcmd.loadUnit(ctx, a.positional[0]);
    const u = lu.unit;
    if (!a.has("no-build") and !try unitcmd.buildPort(ctx, u, lu.lang, unitcmd.optimizeFor(u, "ReleaseSafe"))) return 1;
    const count = try a.int(usize, "cases", 200);
    const seed: u64 = if (a.get("seed")) |_| try a.int(u64, "seed", 0) else blk: {
        var b: [8]u8 = undefined;
        ctx.io.random(&b);
        break :blk std.mem.readInt(u64, &b, .little);
    };
    const time_s = try a.int(u64, "time", 0);
    const opts = try unitcmd.compareOptions(u, a);
    const start = Io.Timestamp.now(ctx.io, .awake);

    var rounds: u64 = 0;
    var total: usize = 0;
    var found: std.ArrayList(unitcmd.Mismatch) = .empty;
    var keep: Io.Writer.Allocating = .init(ctx.arena);
    while (true) : (rounds += 1) {
        // Skip the corpus part of the generator: start far into the random range.
        const req = try unitcmd.buildRequests(ctx, u, count, seed +% rounds *% 7919, null);
        const env: []const [2][]const u8 = &.{.{ "ZIG_ANYTHING_IMPORTING", "1" }};
        const orig = try unitcmd.runDriver(ctx, lu.lang, u, lu.paths.unit_json, "original", req.text, req.funcs.len, env);
        const port = try unitcmd.runDriver(ctx, lu.lang, u, lu.paths.unit_json, "port", req.text, req.funcs.len, &.{});
        for (req.funcs, req.args, orig, port) |f, ar, o, p| {
            const vo = try value.outcome(try value.parse(ctx.arena, o));
            const vp = try value.outcome(try value.parse(ctx.arena, p));
            if (!value.outcomesEqual(vo, vp, opts)) {
                try found.append(ctx.arena, .{ .func = f, .args = ar, .expected = try value.renderOutcome(ctx.arena, vo), .actual = try value.renderOutcome(ctx.arena, vp) });
                try unit_mod.writeCase(&keep.writer, f, ar, o, false);
            }
        }
        total += req.funcs.len;
        const elapsed = start.durationTo(Io.Timestamp.now(ctx.io, .awake));
        if (time_s == 0 or elapsed.nanoseconds >= @as(i96, time_s) * std.time.ns_per_s) break;
    }

    const max = try a.int(usize, "max", 10);
    if (!a.has("json")) for (found.items[0..@min(max, found.items.len)]) |m| {
        try ctx.out.print("MISMATCH {s}({s})\n  original: {s}\n  port:     {s}\n", .{ m.func, std.mem.trim(u8, m.args, "[]"), m.expected, m.actual });
    };
    if (a.has("keep") and found.items.len > 0) {
        const cwd = Io.Dir.cwd();
        const old = cwd.readFileAlloc(ctx.io, lu.paths.cases, ctx.arena, .limited(1 << 30)) catch "";
        try cwd.writeFile(ctx.io, .{ .sub_path = lu.paths.cases, .data = try std.mem.concat(ctx.arena, u8, &.{ old, keep.written() }) });
        if (!a.has("json")) try ctx.out.print("kept {d} mismatching cases in {s}\n", .{ found.items.len, lu.paths.cases });
    }
    if (a.has("json")) {
        try std.json.Stringify.value(.{ .schema = "zig-anything/fuzz@1", .unit = u.name, .cases = total, .seed = seed, .kept = a.has("keep") and found.items.len > 0, .mismatches = found.items }, .{}, ctx.out);
        try ctx.out.writeByte('\n');
    } else try ctx.out.print("fuzz {s}: {d} cases, {d} mismatches (seed {d})\n", .{ u.name, total, found.items.len, seed });
    return if (found.items.len == 0) 0 else 1;
}

// ------------------------------------------------------------ bench

pub const BenchRow = struct {
    @"fn": []const u8,
    calls: usize,
    original_ns: u64,
    port_ns: u64,
    /// zart allocations per call in the port (za_stats); null when the
    /// driver cannot read them (Go, Java, older builds).
    port_native_allocs: ?f64 = null,
    /// Peak native bytes the port held above its start during one pass.
    port_native_peak: ?u64 = null,
    /// Host heap peak of one pass in bytes (Python tracemalloc).
    original_host_peak: ?u64 = null,
    port_host_peak: ?u64 = null,
    /// Host objects allocated per call (Ruby GC.stat, Go mallocs).
    original_host_objects: ?f64 = null,
    port_host_objects: ?f64 = null,
    /// Host heap bytes allocated per call (Java thread allocation counter).
    original_host_bytes: ?f64 = null,
    port_host_bytes: ?f64 = null,
};

fn optBytes(buf: []u8, v: ?u64) []const u8 {
    const x = v orelse return "-";
    if (x >= 10 << 20) return std.fmt.bufPrint(buf, "{d} MiB", .{x >> 20}) catch "?";
    if (x >= 10 << 10) return std.fmt.bufPrint(buf, "{d} KiB", .{x >> 10}) catch "?";
    return std.fmt.bufPrint(buf, "{d} B", .{x}) catch "?";
}

fn optNum(buf: []u8, v: ?f64) []const u8 {
    const x = v orelse return "-";
    return std.fmt.bufPrint(buf, "{d:.2}", .{x}) catch "?";
}

/// Runs the driver's bench mode on the built port. Returns null (after
/// printing the driver's error) when the driver fails.
pub fn runBench(ctx: Ctx, u: unit_mod.Unit, l: lang_mod.Lang, p: unit_mod.Paths, min_ms: u32) !?[]const BenchRow {
    const prefix = try unitcmd.driverCommand(ctx, l, u);
    const argv = try std.mem.concat(ctx.arena, []const u8, &.{ prefix, &.{ "bench", p.unit_json, p.cases, try std.fmt.allocPrint(ctx.arena, "{d}", .{min_ms}) } });
    const r = try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = argv, .env = &.{
        .{ "ZIG_ANYTHING_ZIG", unitcmd.zigExe(ctx.env) },
        .{ "ZIG_ANYTHING_LIB", try scaffold.libPath(ctx.arena, u, l.target()) },
    } });
    if (!r.ok()) {
        try ctx.err.print("error: bench failed\n{s}\n", .{r.stderr});
        return null;
    }
    const B = struct { functions: []const BenchRow };
    const b = try std.json.parseFromSliceLeaky(B, ctx.arena, std.mem.trim(u8, r.stdout, " \r\n"), .{ .ignore_unknown_fields = true });
    return b.functions;
}

pub fn cmdBench(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try unitcmd.parseArgs(ctx, args, &.{"min-ms"}, &.{ "no-build", "json" });
    if (a.positional.len != 1) return error.Usage;
    const lu = try unitcmd.loadUnit(ctx, a.positional[0]);
    const u = lu.unit;
    if (!a.has("no-build") and !try unitcmd.buildPort(ctx, u, lu.lang, unitcmd.optimizeFor(u, "ReleaseFast"))) return 1;
    const min_ms = try a.int(u32, "min-ms", 200);
    const b: struct { functions: []const BenchRow } = .{
        .functions = try runBench(ctx, u, lu.lang, lu.paths, min_ms) orelse return 1,
    };
    var slower: std.ArrayList([]const u8) = .empty;
    for (b.functions) |row| if (row.port_ns >= row.original_ns) try slower.append(ctx.arena, row.@"fn");
    const verdict: []const u8 = if (b.functions.len == 0)
        "no data"
    else if (slower.items.len == 0)
        "ship: the port is faster for every function"
    else if (slower.items.len == b.functions.len)
        "port a bigger unit: the call bridge costs more than the work it replaces"
    else
        try std.fmt.allocPrint(ctx.arena, "keep the slower functions in the original: {s}", .{try std.mem.join(ctx.arena, ", ", slower.items)});

    const bench_path = try std.fs.path.join(ctx.arena, &.{ lu.paths.dir, "bench.json" });
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(.{ .schema = "zig-anything/bench@1", .unit = u.name, .verdict = verdict, .functions = b.functions }, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.writeByte('\n');
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = bench_path, .data = aw.written() });
    if (a.has("json")) {
        try ctx.out.writeAll(aw.written());
        return 0;
    }
    try ctx.out.writeAll("function                  calls   original/call   port/call   speedup   allocs/call   native peak   host peak (orig/port)\n");
    for (b.functions) |row| {
        const sp = @as(f64, @floatFromInt(row.original_ns)) / @as(f64, @floatFromInt(@max(row.port_ns, 1)));
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        var b3: [32]u8 = undefined;
        var b4: [32]u8 = undefined;
        const host_o, const host_p = if (row.original_host_objects != null or row.port_host_objects != null)
            .{ optNum(&b3, row.original_host_objects), optNum(&b4, row.port_host_objects) }
        else if (row.original_host_bytes != null or row.port_host_bytes != null)
            .{ optNum(&b3, row.original_host_bytes), optNum(&b4, row.port_host_bytes) }
        else
            .{ optBytes(&b3, row.original_host_peak), optBytes(&b4, row.port_host_peak) };
        try ctx.out.print("{s:<24} {d:>6}   {d:>10} ns  {d:>8} ns   {d:>6.2}x   {s:>11}   {s:>11}   {s} / {s}\n", .{
            row.@"fn", row.calls, row.original_ns, row.port_ns, sp, optNum(&b1, row.port_native_allocs), optBytes(&b2, row.port_native_peak), host_o, host_p,
        });
    }
    if (b.functions.len > 0) {
        const r0 = b.functions[0];
        const note: ?[]const u8 = if (r0.original_host_objects != null)
            "host column: objects allocated per call (Ruby objects, Go mallocs)"
        else if (r0.original_host_bytes != null)
            "host column: heap bytes allocated per call"
        else if (r0.original_host_peak != null)
            "host column: heap peak of one pass over the cases"
        else
            null;
        if (note) |n| try ctx.out.print("({s})\n", .{n});
    }
    try ctx.out.print("verdict: {s}\n", .{verdict});
    return 0;
}

// ------------------------------------------------------------ report

pub fn cmdReport(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try unitcmd.parseArgs(ctx, args, &.{"out"}, &.{});
    if (a.positional.len != 1) return error.Usage;
    const lu = try unitcmd.loadUnit(ctx, a.positional[0]);
    const u = lu.unit;
    const cwd = Io.Dir.cwd();
    const out_dir = a.get("out") orelse try std.fs.path.join(ctx.arena, &.{ lu.paths.dir, "report" });
    try cwd.createDirPath(ctx.io, out_dir);

    const D = struct { pass: bool = false, total: usize = 0, passed: usize = 0, failed: usize = 0, skipped_flaky: usize = 0 };
    const G = struct { pass: bool = false, rules: []const Rule = &.{} };
    const Bn = struct { verdict: []const u8 = "", functions: []const BenchRow = &.{} };
    const d = readJson(D, ctx, lu.paths.diff);
    const g = readJson(G, ctx, try std.fs.path.join(ctx.arena, &.{ lu.paths.dir, "gate.json" }));
    const b = readJson(Bn, ctx, try std.fs.path.join(ctx.arena, &.{ lu.paths.dir, "bench.json" }));
    const cases = unit_mod.readCases(ctx.arena, ctx.io, lu.paths.cases) catch &.{};

    var aw: Io.Writer.Allocating = .init(ctx.arena);
    const w = &aw.writer;
    try w.print("# {s}: Zig port report\n\n", .{u.name});
    try w.print("| | |\n|---|---|\n| Source | `{s}` ({s}) |\n| Port | `{s}/src/port.zig` |\n| Functions | {d} |\n| Recorded cases | {d} |\n", .{ u.source, u.lang, u.port_dir, u.functions.len, cases.len });
    if (d) |x| try w.print("| Behavior | {d}/{d} cases match{s} |\n", .{ x.passed, x.total, if (x.pass) "" else " (failing)" });
    if (g) |x| try w.print("| Gate | {s} |\n", .{if (x.pass) "passed" else "failed"});
    if (b) |x| try w.print("| Bench | {s} |\n", .{x.verdict});
    try w.writeAll("\n## Functions\n\n| Function | Signature |\n|---|---|\n");
    for (u.functions) |f| {
        try w.print("| `{s}` | (", .{f.name});
        for (f.params, 0..) |p, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{s}: {s}", .{ p.name, p.type });
        }
        try w.print(") → {s} |\n", .{f.returns});
    }
    if (u.kept.len > 0) {
        try w.writeAll("\n## Kept in the original language\n\n| Function | Reason |\n|---|---|\n");
        for (u.kept) |k| try w.print("| `{s}` | {s} |\n", .{ k.name, k.reason });
    }
    if (g) |x| {
        try w.writeAll("\n## Gate\n\n| Rule | Result | Detail |\n|---|---|---|\n");
        for (x.rules) |r| try w.print("| {s} | {s} | {s} |\n", .{ r.name, if (r.pass) "pass" else "FAIL", r.detail });
    }
    if (b) |x| {
        try w.writeAll("\n## Speed (per call, bridge included)\n\n| Function | Original | Port | Speedup |\n|---|---:|---:|---:|\n");
        for (x.functions) |r| {
            const sp = @as(f64, @floatFromInt(r.original_ns)) / @as(f64, @floatFromInt(@max(r.port_ns, 1)));
            try w.print("| `{s}` | {d} ns | {d} ns | {d:.2}x |\n", .{ r.@"fn", r.original_ns, r.port_ns, sp });
        }
    }
    try w.writeAll("\nGenerated by `zig-anything report`. Numbers come from the last diff, gate and bench runs.\n");
    const md_path = try std.fs.path.join(ctx.arena, &.{ out_dir, "REPORT.md" });
    try cwd.writeFile(ctx.io, .{ .sub_path = md_path, .data = aw.written() });

    const matched: []const u8 = if (d) |x| try std.fmt.allocPrint(ctx.arena, "{d}/{d}", .{ x.passed, x.total }) else "not run";
    const ok = if (d) |x| x.pass else false;
    const svg = try std.fmt.allocPrint(ctx.arena,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="360" height="72" viewBox="0 0 360 72" role="img" aria-label="zig-anything {[n]s}: {[m]s} cases match">
        \\  <rect width="360" height="72" rx="8" fill="#1f2328"/>
        \\  <rect x="0" y="0" width="8" height="72" rx="4" fill="{[c]s}"/>
        \\  <text x="24" y="30" font-family="sans-serif" font-size="16" fill="#f0f6fc">{[n]s} → Zig</text>
        \\  <text x="24" y="54" font-family="sans-serif" font-size="13" fill="#9198a1">{[m]s} cases match · {[l]s} · {[f]d} functions</text>
        \\</svg>
        \\
    , .{ .n = u.name, .m = matched, .c = if (ok) "#3fb950" else "#d29922", .l = u.lang, .f = u.functions.len });
    const svg_path = try std.fs.path.join(ctx.arena, &.{ out_dir, "card.svg" });
    try cwd.writeFile(ctx.io, .{ .sub_path = svg_path, .data = svg });
    try ctx.out.print("wrote {s} and {s}\n", .{ md_path, svg_path });
    return 0;
}

fn readJson(comptime T: type, ctx: Ctx, path: []const u8) ?T {
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(64 << 20)) catch return null;
    return std.json.parseFromSliceLeaky(T, ctx.arena, text, .{ .ignore_unknown_fields = true }) catch null;
}

test "port scan finds functions, errors and forbidden constructs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const s = try scanPort(arena.allocator(),
        \\const std = @import("std");
        \\pub fn a(x: i64) !i64 {
        \\    // @ptrCast in a comment is fine
        \\    if (x < 0) return error.ValueError;
        \\    const s = "@panic in a string is fine";
        \\    _ = s;
        \\    return x;
        \\}
        \\pub export fn b() callconv(.c) void {
        \\    unreachable;
        \\}
        \\fn helper() void {}
        \\pub fn c(p: *u8) void {
        \\    // INFALLIBLE: p comes from the caller's buffer
        \\    const q: *u16 = @ptrCast(@alignCast(p));
        \\    _ = q;
        \\    @panic("x");
        \\}
    );
    try std.testing.expectEqual(@as(usize, 3), s.functions.len);
    try std.testing.expectEqualStrings("b", s.functions[1]);
    try std.testing.expectEqual(@as(usize, 1), s.errors.len);
    try std.testing.expectEqualStrings("ValueError", s.errors[0]);
    // unreachable (line 10) and @panic (line 17); the casts are allowed.
    try std.testing.expectEqual(@as(usize, 2), s.findings.len);
    try std.testing.expectEqual(@as(u32, 10), s.findings[0].line);
    try std.testing.expectEqual(@as(u32, 17), s.findings[1].line);
}
