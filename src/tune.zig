//! `tune <unit>`: builds the port with each optimize mode, CPU model and
//! allocator, checks that every build still matches the recording, times
//! it and measures its memory, and picks the best build for a goal.
//!
//!   zig-anything tune colorsys                       speed, default grid
//!   zig-anything tune colorsys --goal memory --apply save the best to unit.json
//!   zig-anything tune colorsys --cpu baseline,x86_64_v3 --optimize ReleaseFast
//!
//! Each build is timed `--repeat` times (default 3) and the fastest run per
//! function counts. Results within `--noise` percent (default 5) of the best
//! are a tie, and the safest of them wins: baseline CPU before an x86-64
//! level before native, ReleaseSafe before ReleaseFast before ReleaseSmall,
//! smp before the other allocators.
//!
//! A build that does not match the recording is never picked. Without
//! --apply, the unit's own settings are rebuilt at the end.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const lang_mod = @import("lang.zig");
const quality = @import("quality.zig");
const scaffold = @import("scaffold.zig");
const unit_mod = @import("unit.zig");
const Unit = unit_mod.Unit;
const unitcmd = @import("unitcmd.zig");
const Ctx = unitcmd.Ctx;

pub const Goal = enum { speed, memory, size };

pub const Combo = struct {
    optimize: []const u8,
    cpu: ?[]const u8,
    allocator: []const u8,
};

pub const Result = struct {
    optimize: []const u8,
    cpu: ?[]const u8,
    allocator: []const u8,
    built: bool = false,
    matches: bool = false,
    passed: usize = 0,
    total: usize = 0,
    /// Geometric mean of port ns per call over the functions (0: no bench).
    port_ns: f64 = 0,
    /// Geometric mean of original ns per call (same run).
    original_ns: f64 = 0,
    /// Largest native peak over the functions, and mean allocations per call.
    native_peak: ?u64 = null,
    native_allocs: ?f64 = null,
    lib_bytes: u64 = 0,
};

const default_optimize = [_][]const u8{ "ReleaseSafe", "ReleaseFast", "ReleaseSmall" };
const default_allocators = [_][]const u8{ "smp", "c" };

fn list(ctx: Ctx, a: *const unitcmd.Args, name: []const u8, default: []const []const u8) ![]const []const u8 {
    const s = a.get(name) orelse return default;
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, s, ',');
    while (it.next()) |x| try out.append(ctx.arena, std.mem.trim(u8, x, " "));
    if (out.items.len == 0) return error.Usage;
    return out.items;
}

/// CPU models worth trying on this machine: portable baseline, this CPU,
/// and the common x86-64 level when the machine has it.
fn defaultCpus(ctx: Ctx) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(ctx.arena, &.{ "baseline", "native" });
    if (builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2)) {
        try out.append(ctx.arena, "x86_64_v3");
    }
    return out.items;
}

fn geomean(xs: []const f64) f64 {
    if (xs.len == 0) return 0;
    var s: f64 = 0;
    for (xs) |x| s += @log(@max(x, 1));
    return @exp(s / @as(f64, @floatFromInt(xs.len)));
}

/// Lower is better. Results that did not build, match or bench sort last.
fn score(r: Result, goal: Goal) f64 {
    if (!r.matches or r.port_ns == 0) return std.math.inf(f64);
    return switch (goal) {
        .speed => r.port_ns,
        // Peak first; speed only breaks ties.
        .memory => @as(f64, @floatFromInt(r.native_peak orelse std.math.maxInt(u32))) * 1e6 + r.port_ns,
        .size => @as(f64, @floatFromInt(r.lib_bytes)) * 1e6 + r.port_ns,
    };
}

fn lessThan(goal: Goal, a: Result, b: Result) bool {
    return score(a, goal) < score(b, goal);
}

/// Smaller is safer or more portable: baseline CPU, checked builds, the
/// default allocator.
fn caution(r: Result) u32 {
    const cpu: u32 = if (r.cpu == null or std.mem.eql(u8, r.cpu.?, "baseline")) 0 else if (std.mem.eql(u8, r.cpu.?, "native")) 2 else 1;
    const opt: u32 = if (std.mem.eql(u8, r.optimize, "ReleaseSafe")) 0 else if (std.mem.eql(u8, r.optimize, "ReleaseFast")) 1 else 2;
    const al: u32 = if (std.mem.eql(u8, r.allocator, "smp")) 0 else 1;
    return cpu * 100 + opt * 10 + al;
}

/// Results within `noise` of the best score are a tie; of those, the most
/// cautious setting wins. Returns null when nothing matched.
pub fn pick(sorted: []const Result, goal: Goal, noise: f64) ?Result {
    if (sorted.len == 0 or score(sorted[0], goal) == std.math.inf(f64)) return null;
    const limit = score(sorted[0], goal) * (1 + noise);
    var best = sorted[0];
    for (sorted[1..]) |r| {
        if (score(r, goal) > limit) break;
        if (caution(r) < caution(best)) best = r;
    }
    return best;
}

fn withCombo(u: Unit, c: Combo) Unit {
    var v = u;
    v.optimize = c.optimize;
    v.cpu = c.cpu;
    v.allocator = c.allocator;
    return v;
}

fn measure(ctx: Ctx, lu: anytype, cases: []const unit_mod.Case, opts: @import("value.zig").CompareOptions, c: Combo, min_ms: u32, repeat: u32) !Result {
    var r: Result = .{ .optimize = c.optimize, .cpu = c.cpu, .allocator = c.allocator };
    const u = withCombo(lu.unit, c);
    _ = try scaffold.write(ctx.arena, ctx.io, u, lu.lang.target(), builtin.zig_version_string);
    r.built = try unitcmd.buildPort(ctx, u, lu.lang, c.optimize);
    if (!r.built) return r;
    const lib = try scaffold.libPath(ctx.arena, u, lu.lang.target());
    if (Io.Dir.cwd().statFile(ctx.io, lib, .{})) |st| r.lib_bytes = st.size else |_| {}
    const d = try unitcmd.diffCases(ctx, u, lu.lang, lu.paths.unit_json, cases, opts);
    r.passed = d.passed;
    r.total = d.total;
    r.matches = d.mismatches.len == 0 and d.total > 0;
    if (!r.matches) return r;
    // Best of `repeat` runs per function: the minimum is the least noisy
    // estimate of what the build can do.
    const rows = try ctx.arena.dupe(quality.BenchRow, try quality.runBench(ctx, u, lu.lang, lu.paths, min_ms) orelse return r);
    var k: u32 = 1;
    while (k < repeat) : (k += 1) {
        const more = try quality.runBench(ctx, u, lu.lang, lu.paths, min_ms) orelse break;
        for (rows) |*row| for (more) |m| if (std.mem.eql(u8, m.@"fn", row.@"fn")) {
            row.port_ns = @min(row.port_ns, m.port_ns);
            row.original_ns = @min(row.original_ns, m.original_ns);
        };
    }
    var pn: std.ArrayList(f64) = .empty;
    var on: std.ArrayList(f64) = .empty;
    var allocs: f64 = 0;
    var have_allocs = false;
    for (rows) |row| {
        try pn.append(ctx.arena, @floatFromInt(row.port_ns));
        try on.append(ctx.arena, @floatFromInt(row.original_ns));
        if (row.port_native_peak) |p| r.native_peak = @max(r.native_peak orelse 0, p);
        if (row.port_native_allocs) |x| {
            allocs += x;
            have_allocs = true;
        }
    }
    r.port_ns = geomean(pn.items);
    r.original_ns = geomean(on.items);
    if (have_allocs and rows.len > 0) r.native_allocs = allocs / @as(f64, @floatFromInt(rows.len));
    return r;
}

fn cpuName(c: ?[]const u8) []const u8 {
    return c orelse "(default)";
}

pub fn cmdTune(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try unitcmd.parseArgs(ctx, args, &.{ "optimize", "cpu", "allocator", "goal", "min-ms", "repeat", "noise", "float-tolerance" }, &.{ "apply", "json", "ignore-key-order", "messages" });
    if (a.positional.len != 1) return error.Usage;
    const lu = try unitcmd.loadUnit(ctx, a.positional[0]);
    const u = lu.unit;
    const goal = std.meta.stringToEnum(Goal, a.get("goal") orelse "speed") orelse {
        try ctx.err.writeAll("error: --goal is speed, memory or size\n");
        return 2;
    };
    switch (try unitcmd.staleness(ctx, u)) {
        .fresh => {},
        else => {
            try ctx.err.print("error: {s} needs a fresh recording; run `zig-anything record {s}`\n", .{ u.name, u.name });
            return 2;
        },
    }
    const cases = try unit_mod.readCases(ctx.arena, ctx.io, lu.paths.cases);
    const opts = try unitcmd.compareOptions(u, a);
    const min_ms = try a.int(u32, "min-ms", 100);
    const repeat = @max(1, try a.int(u32, "repeat", 3));
    const noise_pct = try a.int(u32, "noise", 5);
    const noise = @as(f64, @floatFromInt(noise_pct)) / 100;

    const wasm = lu.lang.target() == .wasm;
    const optimizes = try list(ctx, &a, "optimize", &default_optimize);
    // wasm32: one CPU model, and zart always uses the wasm allocator.
    const cpus: []const ?[]const u8 = if (wasm) &.{null} else blk: {
        const names = try list(ctx, &a, "cpu", try defaultCpus(ctx));
        const out = try ctx.arena.alloc(?[]const u8, names.len);
        for (names, out) |n, *o| o.* = n;
        break :blk out;
    };
    const allocators = if (wasm) &[_][]const u8{"smp"} else try list(ctx, &a, "allocator", &default_allocators);
    for (allocators) |al| if (std.meta.stringToEnum(enum { smp, c, page }, al) == null) {
        try ctx.err.print("error: unknown allocator \"{s}\" (smp, c, page)\n", .{al});
        return 2;
    };

    var results: std.ArrayList(Result) = .empty;
    const n = optimizes.len * cpus.len * allocators.len;
    var i: usize = 0;
    for (optimizes) |o| for (cpus) |cpu| for (allocators) |al| {
        i += 1;
        try ctx.err.print("[{d}/{d}] {s} cpu={s} allocator={s}\n", .{ i, n, o, cpuName(cpu), al });
        try ctx.err.flush();
        try results.append(ctx.arena, try measure(ctx, lu, cases, opts, .{ .optimize = o, .cpu = cpu, .allocator = al }, min_ms, repeat));
    };
    std.mem.sort(Result, results.items, goal, lessThan);
    const best = pick(results.items, goal, noise);

    // Leave the port built with the chosen (or the unit's own) settings.
    var final = u;
    if (best != null and a.has("apply")) {
        final = withCombo(u, .{ .optimize = best.?.optimize, .cpu = best.?.cpu, .allocator = best.?.allocator });
        try unit_mod.save(ctx.arena, ctx.io, final);
    }
    _ = try scaffold.write(ctx.arena, ctx.io, final, lu.lang.target(), builtin.zig_version_string);
    _ = try unitcmd.buildPort(ctx, final, lu.lang, unitcmd.optimizeFor(final, "ReleaseSafe"));

    var aw: Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(.{
        .schema = "zig-anything/tune@1",
        .unit = u.name,
        .goal = @tagName(goal),
        .machine = .{ .arch = @tagName(builtin.cpu.arch), .os = @tagName(builtin.os.tag), .cpu = builtin.cpu.model.name },
        .best = best,
        .applied = best != null and a.has("apply"),
        .results = results.items,
    }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &aw.writer);
    try aw.writer.writeByte('\n');
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try std.fs.path.join(ctx.arena, &.{ lu.paths.dir, "tune.json" }), .data = aw.written() });
    if (a.has("json")) {
        try ctx.out.writeAll(aw.written());
        return if (best != null) 0 else 1;
    }

    try ctx.out.print("{s} on {s}-{s} ({s}), goal {s}:\n", .{ u.name, @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), builtin.cpu.model.name, @tagName(goal) });
    try ctx.out.writeAll("  optimize      cpu          alloc  match       port/call  speedup  native peak  allocs/call    lib size\n");
    for (results.items) |r| {
        var mb: [32]u8 = undefined;
        const match: []const u8 = if (!r.built) "no build" else std.fmt.bufPrint(&mb, "{d}/{d}", .{ r.passed, r.total }) catch "?";
        var pb: [32]u8 = undefined;
        const port: []const u8 = if (r.port_ns == 0) "-" else std.fmt.bufPrint(&pb, "{d:.0} ns", .{r.port_ns}) catch "?";
        var sb: [32]u8 = undefined;
        const sp: []const u8 = if (r.port_ns == 0) "-" else std.fmt.bufPrint(&sb, "{d:.2}x", .{r.original_ns / r.port_ns}) catch "?";
        var kb: [32]u8 = undefined;
        const peak: []const u8 = if (r.native_peak) |p| std.fmt.bufPrint(&kb, "{d} B", .{p}) catch "?" else "-";
        var ab: [32]u8 = undefined;
        const al: []const u8 = if (r.native_allocs) |x| std.fmt.bufPrint(&ab, "{d:.2}", .{x}) catch "?" else "-";
        try ctx.out.print("  {s:<13} {s:<12} {s:<6} {s:<10} {s:>10}  {s:>7}  {s:>11}  {s:>11}  {d:>8} KiB\n", .{ r.optimize, cpuName(r.cpu), r.allocator, match, port, sp, peak, al, r.lib_bytes >> 10 });
    }
    if (best) |b| {
        try ctx.out.print("best for {s}: optimize={s} cpu={s} allocator={s}\n", .{ @tagName(goal), b.optimize, cpuName(b.cpu), b.allocator });
        if (score(b, goal) > score(results.items[0], goal)) {
            try ctx.out.print("(the top results are within {d}% of each other, which is measurement noise; picked the safest and most portable of them)\n", .{noise_pct});
        }
        if (b.cpu != null and std.mem.eql(u8, b.cpu.?, "native")) {
            try ctx.out.writeAll("note: cpu \"native\" runs on this kind of machine only; ship packages with baseline or an x86-64 level\n");
        }
        if (a.has("apply")) {
            try ctx.out.print("saved to {s}; the port is built with it\n", .{lu.paths.unit_json});
        } else {
            try ctx.out.writeAll("run again with --apply to save it to unit.json\n");
        }
        return 0;
    }
    try ctx.out.writeAll("no build matched the recording; fix the port first (zig-anything diff)\n");
    return 1;
}

test "geometric mean and scores" {
    try std.testing.expectApproxEqRel(@as(f64, 10), geomean(&.{ 1, 100 }), 1e-9);
    const fast: Result = .{ .optimize = "ReleaseFast", .cpu = null, .allocator = "smp", .built = true, .matches = true, .port_ns = 100, .native_peak = 4096 };
    const small: Result = .{ .optimize = "ReleaseSmall", .cpu = null, .allocator = "smp", .built = true, .matches = true, .port_ns = 150, .native_peak = 1024 };
    const broken: Result = .{ .optimize = "ReleaseFast", .cpu = "native", .allocator = "c", .built = true, .matches = false, .port_ns = 1 };
    try std.testing.expect(lessThan(.speed, fast, small));
    try std.testing.expect(lessThan(.memory, small, fast));
    try std.testing.expect(lessThan(.speed, small, broken));
    // A native build 2% faster than baseline is noise: baseline wins.
    const native: Result = .{ .optimize = "ReleaseFast", .cpu = "native", .allocator = "smp", .built = true, .matches = true, .port_ns = 98 };
    const sorted = [_]Result{ native, fast, small, broken };
    try std.testing.expectEqual(@as(?[]const u8, null), pick(&sorted, .speed, 0.05).?.cpu);
    try std.testing.expectEqualStrings("native", pick(&sorted, .speed, 0.01).?.cpu.?);
    try std.testing.expect(pick(&.{broken}, .speed, 0.05) == null);
}
