//! `map`: the whole port at a glance, and `clean`: remove build outputs.
//!
//!   zig-anything map            every unit: source, port, cases, last diff,
//!                               gate, enable state; app front door; source
//!                               files not ported yet; stale recordings
//!   zig-anything map --write    also save zig/PORT_MAP.md (commit it: an
//!                               upstream change then shows as a diff)
//!   zig-anything map --check    exit 1 while any recording is stale (CI)
//!   zig-anything clean          remove zig-out/.zig-cache of every port and
//!                               the driver binaries (--dry-run: sizes only)

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const lang_mod = @import("lang.zig");
const Lang = lang_mod.Lang;
const unit_mod = @import("unit.zig");
const Unit = unit_mod.Unit;
const unitcmd = @import("unitcmd.zig");
const Ctx = unitcmd.Ctx;

pub const Row = struct {
    name: []const u8,
    lang: []const u8,
    source: []const u8,
    port_dir: []const u8,
    functions: usize,
    cases: usize,
    /// "fresh", "stale" (source changed since record), "unrecorded",
    /// "missing" (source file gone).
    recording: []const u8,
    diff: ?struct { passed: usize, total: usize, pass: bool } = null,
    gate: ?bool = null,
    enabled: ?bool = null,
    verdict: ?[]const u8 = null,
};

pub const AppRow = struct { name: []const u8, dir: []const u8, wired: []const []const u8 };

pub const PortMap = struct {
    schema: []const u8 = "zig-anything/map@1",
    units: []const Row,
    app: ?AppRow = null,
    not_ported: []const []const u8,
    stale: []const []const u8,
};

fn readJson(comptime T: type, ctx: Ctx, path: []const u8) ?T {
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(64 << 20)) catch return null;
    return std.json.parseFromSliceLeaky(T, ctx.arena, text, .{ .ignore_unknown_fields = true }) catch null;
}

fn countLines(ctx: Ctx, path: []const u8) usize {
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(1 << 30)) catch return 0;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (std.mem.trim(u8, l, " \r\t").len > 0) n += 1;
    }
    return n;
}

/// Unit names under zig-anything/units, sorted.
pub fn unitNames(ctx: Ctx) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    const dir_path = try std.fs.path.join(ctx.arena, &.{ unit_mod.root_dir, "units" });
    var dir = Io.Dir.cwd().openDir(ctx.io, dir_path, .{ .iterate = true }) catch return list.items;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |e| {
        if (e.kind != .directory) continue;
        const uj = try std.fs.path.join(ctx.arena, &.{ dir_path, e.name, "unit.json" });
        if (Io.Dir.cwd().statFile(ctx.io, uj, .{})) |_| {
            try list.append(ctx.arena, try ctx.arena.dupe(u8, e.name));
        } else |_| {}
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return list.items;
}

fn row(ctx: Ctx, name: []const u8) !?Row {
    const lu = unit_mod.load(ctx.arena, ctx.io, name) catch return null;
    const u = lu.unit;
    const l = Lang.fromName(u.lang);
    const source_exists = if (Io.Dir.cwd().statFile(ctx.io, u.source, .{})) |_| true else |_| false;
    const rec: []const u8 = if (!source_exists) "missing" else switch (try unitcmd.staleness(ctx, u)) {
        .fresh => "fresh",
        .stale => "stale",
        .unrecorded => "unrecorded",
    };
    var r: Row = .{
        .name = u.name,
        .lang = u.lang,
        .source = u.source,
        .port_dir = u.port_dir,
        .functions = u.functions.len,
        .cases = countLines(ctx, lu.paths.cases),
        .recording = rec,
    };
    const D = struct { pass: bool = false, total: usize = 0, passed: usize = 0 };
    if (readJson(D, ctx, lu.paths.diff)) |d| r.diff = .{ .passed = d.passed, .total = d.total, .pass = d.pass };
    const G = struct { pass: bool = false };
    if (readJson(G, ctx, try std.fs.path.join(ctx.arena, &.{ lu.paths.dir, "gate.json" }))) |g| r.gate = g.pass;
    const B = struct { verdict: []const u8 = "" };
    if (readJson(B, ctx, try std.fs.path.join(ctx.arena, &.{ lu.paths.dir, "bench.json" }))) |b| r.verdict = b.verdict;
    if (l) |lang| if (source_exists and lang_mod.supportsEnable(lang)) {
        r.enabled = lang_mod.isEnabled(ctx.arena, ctx.io, lang, u) catch null;
    };
    return r;
}

const skip_dirs = [_][]const u8{ "zig-anything", "zig", "zig-out", "node_modules", "vendor", "target", "dist", "build", "__pycache__", "venv" };

/// Source files of supported languages that no unit ports. Skips hidden
/// folders, generated folders and test files.
fn notPorted(ctx: Ctx, units: []const Row) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var root = Io.Dir.cwd().openDir(ctx.io, ".", .{ .iterate = true }) catch return list.items;
    defer root.close(ctx.io);
    var w = try root.walkSelectively(ctx.arena);
    defer w.deinit();
    while (try w.next(ctx.io)) |e| {
        if (e.basename.len > 0 and e.basename[0] == '.') continue;
        if (e.kind == .directory) {
            var skip = false;
            for (skip_dirs) |s| if (std.mem.eql(u8, e.basename, s)) {
                skip = true;
            };
            if (!skip) try w.enter(ctx.io, e);
            continue;
        }
        if (e.kind != .file) continue;
        if (Lang.detect(e.basename) == null) continue;
        if (std.mem.startsWith(u8, e.basename, "test_") or std.mem.indexOf(u8, e.basename, "_test.") != null or std.mem.indexOf(u8, e.basename, ".test.") != null) continue;
        const path = try ctx.arena.dupe(u8, e.path);
        var ported = false;
        for (units) |u| {
            const s = if (std.mem.startsWith(u8, u.source, "./")) u.source[2..] else u.source;
            if (std.mem.eql(u8, s, path)) ported = true;
        }
        if (!ported) try list.append(ctx.arena, path);
        if (list.items.len >= 200) break;
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return list.items;
}

pub fn build(ctx: Ctx) !PortMap {
    var rows: std.ArrayList(Row) = .empty;
    var stale: std.ArrayList([]const u8) = .empty;
    for (try unitNames(ctx)) |n| if (try row(ctx, n)) |r| {
        try rows.append(ctx.arena, r);
        if (std.mem.eql(u8, r.recording, "stale") or std.mem.eql(u8, r.recording, "missing")) try stale.append(ctx.arena, r.name);
    };
    var app: ?AppRow = null;
    const FD = struct { name: []const u8 = "app", dir: []const u8 = "", wired: []const []const u8 = &.{} };
    if (readJson(FD, ctx, try std.fs.path.join(ctx.arena, &.{ unit_mod.root_dir, "front-door.json" }))) |fd| {
        app = .{ .name = fd.name, .dir = fd.dir, .wired = fd.wired };
    }
    return .{ .units = rows.items, .app = app, .not_ported = try notPorted(ctx, rows.items), .stale = stale.items };
}

fn yesNo(v: ?bool, yes: []const u8, no: []const u8) []const u8 {
    return if (v) |x| (if (x) yes else no) else "-";
}

pub fn markdown(ctx: Ctx, m: PortMap) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    const w = &aw.writer;
    try w.writeAll("# Port map\n\nGenerated by `zig-anything map --write`. Commit it: a change upstream shows here as a diff.\n\n");
    if (m.units.len == 0) {
        try w.writeAll("No units yet. Start with `zig-anything bridge <file>`.\n");
    } else {
        try w.writeAll("| Unit | Lang | Source | Port | Functions | Cases | Recording | Diff | Gate | Enabled |\n|---|---|---|---|---:|---:|---|---|---|---|\n");
        for (m.units) |r| {
            var db: [48]u8 = undefined;
            const diff: []const u8 = if (r.diff) |d| (std.fmt.bufPrint(&db, "{d}/{d}{s}", .{ d.passed, d.total, if (d.pass) "" else " (failing)" }) catch "?") else "-";
            const rec: []const u8 = if (std.mem.eql(u8, r.recording, "stale")) "**changed**: record again" else if (std.mem.eql(u8, r.recording, "missing")) "**source missing**" else r.recording;
            try w.print("| {s} | {s} | `{s}` | `{s}` | {d} | {d} | {s} | {s} | {s} | {s} |\n", .{ r.name, r.lang, r.source, r.port_dir, r.functions, r.cases, rec, diff, yesNo(r.gate, "passed", "failed"), yesNo(r.enabled, "yes", "no") });
        }
    }
    if (m.app) |a| {
        try w.print("\n## App front door\n\n`{s}` ({s}): ", .{ a.name, a.dir });
        if (a.wired.len == 0) {
            try w.writeAll("every command still goes to the original.\n");
        } else {
            try w.print("{d} command(s) answered in Zig: {s}. Others go to the original.\n", .{ a.wired.len, try std.mem.join(ctx.arena, ", ", a.wired) });
        }
    }
    if (m.stale.len > 0) {
        try w.print("\n## Changed since recorded\n\n{s}\n\nFor each: `zig-anything record <unit>`, then `zig-anything diff <unit>`. The new mismatches are what changed upstream.\n", .{try std.mem.join(ctx.arena, ", ", m.stale)});
    }
    try w.writeAll("\n## Not ported yet\n\n");
    if (m.not_ported.len == 0) {
        try w.writeAll("Nothing: every source file found has a unit.\n");
    } else {
        for (m.not_ported) |p| try w.print("* `{s}`\n", .{p});
    }
    return aw.toOwnedSlice();
}

pub fn cmdMap(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try unitcmd.parseArgs(ctx, args, &.{"out"}, &.{ "write", "check", "json" });
    const m = try build(ctx);
    if (a.has("json")) {
        try std.json.Stringify.value(m, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, ctx.out);
        try ctx.out.writeByte('\n');
    } else {
        try ctx.out.writeAll(try markdown(ctx, m));
    }
    if (a.has("write")) {
        const out = a.get("out") orelse "zig/PORT_MAP.md";
        if (std.fs.path.dirname(out)) |d| try Io.Dir.cwd().createDirPath(ctx.io, d);
        try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out, .data = try markdown(ctx, m) });
        try ctx.err.print("wrote {s}\n", .{out});
    }
    if (a.has("check") and m.stale.len > 0) {
        try ctx.err.print("error: recordings are stale for: {s}\n", .{try std.mem.join(ctx.arena, ", ", m.stale)});
        return 1;
    }
    return 0;
}

// ------------------------------------------------------------ clean

fn treeSize(ctx: Ctx, path: []const u8) !?u64 {
    var dir = Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch return null;
    defer dir.close(ctx.io);
    var total: u64 = 0;
    var w = try dir.walk(ctx.arena);
    defer w.deinit();
    while (try w.next(ctx.io)) |e| {
        if (e.kind != .file) continue;
        const st = e.dir.statFile(ctx.io, e.basename, .{}) catch continue;
        total += st.size;
    }
    return total;
}

/// Build outputs zig-anything made for one unit; all can be rebuilt.
fn buildOutputs(ctx: Ctx, u: Unit) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(ctx.arena, try std.fs.path.join(ctx.arena, &.{ u.port_dir, "zig-out" }));
    try list.append(ctx.arena, try std.fs.path.join(ctx.arena, &.{ u.port_dir, ".zig-cache" }));
    const ud = try std.fs.path.join(ctx.arena, &.{ unit_mod.root_dir, "units", u.name });
    try list.append(ctx.arena, try std.fs.path.join(ctx.arena, &.{ ud, "go", "bin" }));
    try list.append(ctx.arena, try std.fs.path.join(ctx.arena, &.{ ud, "java", "classes" }));
    // C units: the original compiled by the driver.
    try list.append(ctx.arena, try std.fs.path.join(ctx.arena, &.{ unit_mod.root_dir, ".cache", u.name }));
    return list.items;
}

pub fn cmdClean(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try unitcmd.parseArgs(ctx, args, &.{}, &.{"dry-run"});
    var names: []const []const u8 = a.positional;
    if (names.len == 0) names = try unitNames(ctx);
    var total: u64 = 0;
    var count: usize = 0;
    for (names) |n| {
        const lu = unit_mod.load(ctx.arena, ctx.io, n) catch {
            try ctx.err.print("error: no unit {s}\n", .{n});
            return 2;
        };
        for (try buildOutputs(ctx, lu.unit)) |p| {
            const size = try treeSize(ctx, p) orelse continue;
            total += size;
            count += 1;
            try ctx.out.print("{s}{s} ({d} KiB)\n", .{ if (a.has("dry-run")) "would remove " else "removed ", p, size >> 10 });
            if (!a.has("dry-run")) try Io.Dir.cwd().deleteTree(ctx.io, p);
        }
    }
    try ctx.out.print("{s} {d} folder(s), {d} KiB. Recordings, ports and wrappers are kept; the next build recreates the rest.\n", .{ if (a.has("dry-run")) "would remove" else "removed", count, total >> 10 });
    return 0;
}
