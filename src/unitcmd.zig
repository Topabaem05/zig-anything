//! Unit mode commands: analyze, bridge, refresh, record, build, diff,
//! enable, disable. Later milestones add fuzz, bench, gate and report in
//! quality.zig.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const exec = @import("exec.zig");
const gen = @import("gen.zig");
const lang_mod = @import("lang.zig");
const Lang = lang_mod.Lang;
const scaffold = @import("scaffold.zig");
const unit_mod = @import("unit.zig");
const Unit = unit_mod.Unit;
const value = @import("value.zig");
const cdecl = @import("cdecl.zig");

pub const Ctx = struct {
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    out: *Io.Writer,
    err: *Io.Writer,
};

// ------------------------------------------------------------ options

pub const Args = struct {
    positional: []const []const u8,
    values: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
    flags: std.StringHashMapUnmanaged(void) = .empty,

    pub fn get(a: *const Args, name: []const u8) ?[]const u8 {
        const l = a.values.get(name) orelse return null;
        return if (l.items.len > 0) l.items[l.items.len - 1] else null;
    }
    pub fn all(a: *const Args, name: []const u8) []const []const u8 {
        const l = a.values.get(name) orelse return &.{};
        return l.items;
    }
    pub fn has(a: *const Args, name: []const u8) bool {
        return a.flags.contains(name);
    }
    pub fn int(a: *const Args, comptime T: type, name: []const u8, default: T) !T {
        const s = a.get(name) orelse return default;
        return std.fmt.parseInt(T, s, 10) catch error.Usage;
    }
    pub fn float(a: *const Args, name: []const u8, default: f64) !f64 {
        const s = a.get(name) orelse return default;
        return std.fmt.parseFloat(f64, s) catch error.Usage;
    }
};

/// Parses `--name value` for names in `valued`, `--flag` for names in
/// `bools`, everything else is positional.
pub fn parseArgs(ctx: Ctx, args: []const []const u8, valued: []const []const u8, bools: []const []const u8) !Args {
    var a: Args = .{ .positional = &.{} };
    var pos: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    outer: while (i < args.len) : (i += 1) {
        const s = args[i];
        if (std.mem.startsWith(u8, s, "--") and s.len > 2) {
            const name = s[2..];
            for (valued) |v| if (std.mem.eql(u8, v, name)) {
                if (i + 1 >= args.len) {
                    try ctx.err.print("error: --{s} needs a value\n", .{name});
                    return error.Usage;
                }
                i += 1;
                const gop = try a.values.getOrPut(ctx.arena, name);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(ctx.arena, args[i]);
                continue :outer;
            };
            for (bools) |b| if (std.mem.eql(u8, b, name)) {
                try a.flags.put(ctx.arena, name, {});
                continue :outer;
            };
            try ctx.err.print("error: unknown option --{s}\n", .{name});
            return error.Usage;
        }
        try pos.append(ctx.arena, s);
    }
    a.positional = pos.items;
    return a;
}

fn needUnit(ctx: Ctx, a: Args) ![]const u8 {
    if (a.positional.len != 1) {
        try ctx.err.writeAll("error: give one unit name (or path to unit.json)\n");
        return error.Usage;
    }
    return a.positional[0];
}

pub fn loadUnit(ctx: Ctx, ref: []const u8) !struct { unit: Unit, paths: unit_mod.Paths, lang: Lang } {
    const l = unit_mod.load(ctx.arena, ctx.io, ref) catch |e| switch (e) {
        error.UnknownUnit => {
            try ctx.err.print("error: no unit {s} (looked for {s}/units/{s}/unit.json; run `zig-anything bridge` first)\n", .{ ref, unit_mod.root_dir, ref });
            return error.Reported;
        },
        else => return e,
    };
    const lg = Lang.fromName(l.unit.lang) orelse {
        try ctx.err.print("error: unit {s} has unknown language {s}\n", .{ l.unit.name, l.unit.lang });
        return error.Reported;
    };
    return .{ .unit = l.unit, .paths = l.paths, .lang = lg };
}

// ------------------------------------------------------------ drivers

pub fn driverCommand(ctx: Ctx, l: Lang, u: ?Unit) ![]const []const u8 {
    return switch (l) {
        .go => try @import("lang_go.zig").driverArgv(ctx, u orelse return error.NeedUnit),
        .java, .kotlin => try @import("lang_java.zig").driverArgv(ctx, u orelse return error.NeedUnit),
        .csharp => try @import("lang_csharp.zig").driverArgv(ctx, u orelse return error.NeedUnit),
        .php => blk: {
            const argv = try lang_mod.driverArgv(ctx.arena, ctx.io, l, if (u) |x| x.interpreter else l.defaultInterpreter());
            // The unit's extension for typed calls, when it was built.
            const x = u orelse break :blk argv;
            const ext = try @import("lang_php.zig").extensionPath(ctx, x);
            const abs = Io.Dir.cwd().realPathFileAlloc(ctx.io, ext, ctx.arena) catch break :blk argv;
            var out: std.ArrayList([]const u8) = .empty;
            try out.append(ctx.arena, argv[0]);
            try out.appendSlice(ctx.arena, &.{ "-d", try std.fmt.allocPrint(ctx.arena, "extension={s}", .{abs}) });
            try out.appendSlice(ctx.arena, argv[1..]);
            break :blk out.items;
        },
        else => try lang_mod.driverArgv(ctx.arena, ctx.io, l, if (u) |x| x.interpreter else l.defaultInterpreter()),
    };
}

/// Runs the driver in `mode` with request lines; returns one outcome line per request.
pub fn runDriver(ctx: Ctx, l: Lang, u: Unit, unit_json: []const u8, mode: []const u8, requests: []const u8, expect_lines: usize, extra_env: []const [2][]const u8) ![]const []const u8 {
    const prefix0 = try driverCommand(ctx, l, u);
    // JS: --node-args go between node and the driver script.
    const prefix = if (l == .js and u.node_args.len > 0 and prefix0.len >= 2)
        try std.mem.concat(ctx.arena, []const u8, &.{ prefix0[0..1], u.node_args, prefix0[1..] })
    else
        prefix0;
    const argv = try std.mem.concat(ctx.arena, []const u8, &.{ prefix, &.{ mode, unit_json } });
    const env = try std.mem.concat(ctx.arena, [2][]const u8, &.{ extra_env, &.{
        .{ "ZIG_ANYTHING_ZIG", zigExe(ctx.env) },
        .{ "ZIG_ANYTHING_LIB", try scaffold.libPath(ctx.arena, u, l.target()) },
    } });
    const r = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = argv, .stdin = requests, .env = env }) catch |e| switch (e) {
        error.CommandNotFound => {
            try ctx.err.print("error: cannot run {s} (is it installed and on PATH?)\n", .{argv[0]});
            return error.Reported;
        },
        else => return e,
    };
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, r.stdout, '\n');
    while (it.next()) |line| if (line.len > 0) try lines.append(ctx.arena, line);
    if (!r.ok() or lines.items.len != expect_lines) {
        try ctx.err.print("error: the {s} driver ({s} mode) failed: {d} of {d} results\n", .{ @tagName(l), mode, lines.items.len, expect_lines });
        if (r.stderr.len > 0) try ctx.err.print("{s}\n", .{r.stderr[0..@min(r.stderr.len, 4000)]});
        return error.Reported;
    }
    return lines.items;
}

pub const Analysis = struct {
    module: ?[]const u8 = null,
    functions: []const unit_mod.Function,
    risks: []const struct { line: u32 = 0, kind: []const u8 = "", detail: []const u8 = "" } = &.{},
};

pub fn analyzeSource(ctx: Ctx, l: Lang, source: []const u8, interpreter: ?[]const u8) !struct { json: []const u8, analysis: Analysis } {
    if (l == .c) {
        const json = try cdecl.analyze(ctx.arena, ctx.io, source);
        return .{ .json = json, .analysis = try std.json.parseFromSliceLeaky(Analysis, ctx.arena, json, .{ .ignore_unknown_fields = true }) };
    }
    if (l == .go or l.isJvm() or l == .csharp) {
        const json = switch (l) {
            .go => try @import("lang_go.zig").analyze(ctx, source),
            .csharp => try @import("lang_csharp.zig").analyze(ctx, source),
            else => try @import("lang_java.zig").analyze(ctx, source),
        };
        return .{ .json = json, .analysis = try std.json.parseFromSliceLeaky(Analysis, ctx.arena, json, .{ .ignore_unknown_fields = true }) };
    }
    const prefix = try lang_mod.driverArgv(ctx.arena, ctx.io, l, interpreter orelse l.defaultInterpreter());
    const argv = try std.mem.concat(ctx.arena, []const u8, &.{ prefix, &.{ "analyze", source } });
    const r = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = argv }) catch |e| switch (e) {
        error.CommandNotFound => {
            try ctx.err.print("error: cannot run {s}\n", .{argv[0]});
            return error.Reported;
        },
        else => return e,
    };
    if (!r.ok()) {
        try ctx.err.print("error: analyze failed for {s}\n{s}\n", .{ source, r.stderr });
        return error.Reported;
    }
    const json = std.mem.trim(u8, r.stdout, " \r\n");
    return .{ .json = json, .analysis = try std.json.parseFromSliceLeaky(Analysis, ctx.arena, json, .{ .ignore_unknown_fields = true }) };
}

fn detectLang(ctx: Ctx, a: Args, source: []const u8) !Lang {
    if (a.get("lang")) |n| return Lang.fromName(n) orelse {
        try ctx.err.print("error: unknown --lang {s} (python, c, js, go, ruby, java, php, kotlin)\n", .{n});
        return error.Usage;
    };
    return Lang.detect(source) orelse {
        try ctx.err.print("error: cannot tell the language of {s}; pass --lang\n", .{source});
        return error.Usage;
    };
}

// ------------------------------------------------------------ analyze

pub fn cmdAnalyze(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try parseArgs(ctx, args, &.{"lang"}, &.{ "json", "write" });
    if (a.positional.len != 1) {
        try ctx.err.writeAll("error: give one source file, or a folder for a port plan\n");
        return error.Usage;
    }
    if (Io.Dir.cwd().statFile(ctx.io, a.positional[0], .{})) |st| {
        if (st.kind == .directory) return @import("plan.zig").cmdPlan(ctx, a.positional[0], a.has("json"), a.has("write"));
    } else |_| {}
    const l = try detectLang(ctx, a, a.positional[0]);
    const res = try analyzeSource(ctx, l, a.positional[0], null);
    try ctx.out.print("{s}\n", .{res.json});
    return 0;
}

// ------------------------------------------------------------ bridge / refresh

/// A type with each whole-word generic name replaced by "any" (a JSON value).
fn replaceGenerics(arena: Allocator, ty: []const u8, generics: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < ty.len) {
        if (std.ascii.isAlphabetic(ty[i]) or ty[i] == '_') {
            var j = i;
            while (j < ty.len and (std.ascii.isAlphanumeric(ty[j]) or ty[j] == '_')) j += 1;
            const word = ty[i..j];
            var hit = false;
            for (generics) |g| if (std.mem.eql(u8, g, word)) {
                hit = true;
            };
            try out.appendSlice(arena, if (hit) "any" else word);
            i = j;
        } else {
            try out.append(arena, ty[i]);
            i += 1;
        }
    }
    return out.items;
}

/// `shadow <unit> [--out FILE] [--log FILE]`: a drop-in module that gives
/// callers the original's results and checks the port against them on
/// every call, logging mismatches (the wrapper in shadow mode, set for this
/// module only).
pub fn cmdShadow(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try parseArgs(ctx, args, &.{ "out", "log" }, &.{});
    const lu = try loadUnit(ctx, try needUnit(ctx, a));
    const u = lu.unit;
    const log_default = try std.fs.path.join(ctx.arena, &.{ lu.paths.dir, "shadow.log" });
    const log_abs = try std.fs.path.resolve(ctx.arena, &.{ try Io.Dir.cwd().realPathFileAlloc(ctx.io, ".", ctx.arena), a.get("log") orelse log_default });
    switch (lu.lang) {
        .go, .java, .kotlin, .c => {
            const sn = @import("shadow_native.zig");
            const written = switch (lu.lang) {
                .go => try sn.goShadow(ctx, u, a.get("out"), log_abs),
                .c => try sn.cShadow(ctx, u, a.get("out"), log_abs),
                else => try sn.javaShadow(ctx, u, a.get("out"), log_abs),
            };
            try ctx.out.print("wrote {s}: the original's results for callers, the port checked on every call; mismatches go to {s}\n", .{ written, log_abs });
            return 0;
        },
        else => {},
    }
    const out = a.get("out") orelse switch (lu.lang) {
        .python => try std.fmt.allocPrint(ctx.arena, "{s}/python/{s}_shadow.py", .{ u.port_dir, u.name }),
        .js => try std.fmt.allocPrint(ctx.arena, "{s}/js/{s}.shadow.mjs", .{ u.port_dir, u.name }),
        .ruby => try std.fmt.allocPrint(ctx.arena, "{s}/ruby/{s}_shadow.rb", .{ u.port_dir, u.name }),
        else => {
            try ctx.err.print("error: no shadow module for {s} units yet", .{@tagName(lu.lang)});
            if (lu.lang == .php) try ctx.err.writeAll("; the PHP wrapper runs both with ZIG_ANYTHING_MODE=shadow");
            try ctx.err.writeAll("\n");
            return 2;
        },
    };
    const wrapper_rel = try lang_mod.relFromFile(ctx.arena, ctx.io, ctx.env, out, u.wrapper);
    const source_rel = try lang_mod.relFromFile(ctx.arena, ctx.io, ctx.env, out, u.source);
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    const w = &aw.writer;
    switch (lu.lang) {
        .python => {
            try w.print(
                \\"""Generated by `zig-anything shadow {[n]s}`: import this module where the code imported
                \\the original. Callers get the original's results; the Zig port runs too, and every
                \\mismatch goes to the shadow log ($ZIG_ANYTHING_SHADOW_LOG, default {[log]s})."""
                \\import importlib.util as _u
                \\import os as _os
                \\
                \\_here = _os.path.dirname(_os.path.abspath(__file__))
                \\_spec = _u.spec_from_file_location("_za_shadow_{[n]s}", _os.path.join(_here, {[w]f}))
                \\_m = _u.module_from_spec(_spec)
                \\_spec.loader.exec_module(_m)
                \\_m._cfg["mode"] = "shadow"
                \\_m._cfg["shadow_log"] = _os.environ.get("ZIG_ANYTHING_SHADOW_LOG", {[logj]f})
                \\_m._fast[0] = False
                \\_m._rebind()
                \\for _n in list(_m.FUNCTIONS) + [b[0] for b in _m.BATCHES]:
                \\    globals()[_n] = getattr(_m, _n)
                \\
            , .{ .n = u.name, .w = std.json.fmt(wrapper_rel, .{}), .log = log_abs, .logj = std.json.fmt(log_abs, .{}) });
        },
        .js => {
            const spec_w = if (std.mem.startsWith(u8, wrapper_rel, ".")) wrapper_rel else try std.fmt.allocPrint(ctx.arena, "./{s}", .{wrapper_rel});
            const spec_s = if (std.mem.startsWith(u8, source_rel, ".")) source_rel else try std.fmt.allocPrint(ctx.arena, "./{s}", .{source_rel});
            try w.print(
                \\// Generated by `zig-anything shadow {[n]s}`: import this module where the code imported the
                \\// original. Callers get the original's results; the Zig port runs too, and every mismatch
                \\// goes to the shadow log ($ZIG_ANYTHING_SHADOW_LOG, default {[log]s}).
                \\import * as original from {[s]f};
                \\import {{ install, __zaSetMode }} from {[w]f};
                \\__zaSetMode("shadow", globalThis.process?.env?.ZIG_ANYTHING_SHADOW_LOG || {[logj]f});
                \\const shadowed = install(original);
                \\
            , .{ .n = u.name, .log = log_abs, .logj = std.json.fmt(log_abs, .{}), .s = std.json.fmt(spec_s, .{}), .w = std.json.fmt(spec_w, .{}) });
            for (u.functions) |f| try w.print("export const {s} = shadowed.{s};\n", .{ f.name, f.name });
        },
        .ruby => {
            const mod = try std.fmt.allocPrint(ctx.arena, "ZigAnything_{s}", .{u.name});
            try w.print(
                \\# Generated by `zig-anything shadow {[n]s}`: require this file where the code required the
                \\# wrapper. Callers get the original's results; the Zig port runs too, and every mismatch
                \\# goes to the shadow log ($ZIG_ANYTHING_SHADOW_LOG, default {[log]s}).
                \\require_relative {[w]f}
                \\{[m]s}.set_mode!("shadow", ENV["ZIG_ANYTHING_SHADOW_LOG"] || {[logj]f})
                \\
            , .{ .n = u.name, .log = log_abs, .logj = std.json.fmt(log_abs, .{}), .w = std.json.fmt(std.mem.trimEnd(u8, wrapper_rel, ".rb"), .{}), .m = mod });
        },
        else => unreachable,
    }
    if (std.fs.path.dirname(out)) |d| try Io.Dir.cwd().createDirPath(ctx.io, d);
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = out, .data = aw.written() });
    try ctx.out.print("wrote {s}: the original's results for callers, the port checked on every call; mismatches go to {s}\n", .{ out, log_abs });
    return 0;
}

pub fn cmdBridge(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try parseArgs(ctx, args, &.{ "lang", "name", "fn", "interpreter", "batch", "keep", "as-json" }, &.{"force"});
    if (a.positional.len != 1) {
        try ctx.err.writeAll("error: give one source file: zig-anything bridge <file> [--fn NAME]... [--batch FN:PARAM]...\n");
        return error.Usage;
    }
    const source = a.positional[0];
    const l = try detectLang(ctx, a, source);
    const cwd = Io.Dir.cwd();
    if (cwd.statFile(ctx.io, source, .{})) |_| {} else |_| {
        try ctx.err.print("error: no such file {s}\n", .{source});
        return error.Reported;
    }
    const interpreter = a.get("interpreter") orelse l.defaultInterpreter();
    const res = try analyzeSource(ctx, l, source, interpreter);

    var chosen: std.ArrayList(unit_mod.Function) = .empty;
    var kept: std.ArrayList(unit_mod.Kept) = .empty;
    const wanted = a.all("fn");
    const as_json = a.all("as-json");
    outer: for (res.analysis.functions) |f0| {
        var f = f0;
        if (wanted.len > 0) {
            var hit = false;
            for (wanted) |w| if (std.mem.eql(u8, w, f.name)) {
                hit = true;
            };
            if (!hit) continue;
        }
        // --keep NAME or "NAME: reason": stays in the original language.
        for (a.all("keep")) |k| {
            const colon = std.mem.indexOfScalar(u8, k, ':');
            const kn = std.mem.trim(u8, if (colon) |c| k[0..c] else k, " ");
            if (!std.mem.eql(u8, kn, f.name)) continue;
            const reason = if (colon) |c| std.mem.trim(u8, k[c + 1 ..], " ") else "kept by --keep";
            try kept.append(ctx.arena, .{ .name = f.name, .reason = reason });
            continue :outer;
        }
        // Type parameters cross as JSON values only when asked (--as-json T).
        for (f.generics) |g| {
            var ok = false;
            for (as_json) |j| if (std.mem.eql(u8, j, g)) {
                ok = true;
            };
            if (!ok) {
                try kept.append(ctx.arena, .{ .name = f.name, .reason = try std.fmt.allocPrint(ctx.arena, "generic <{s}>: bridge with --as-json {s} if the app only fills it with data", .{ g, g }) });
                continue :outer;
            }
        }
        if (f.generics.len > 0) {
            const ps = try ctx.arena.dupe(unit_mod.Param, f.params);
            for (ps) |*p| p.type = try replaceGenerics(ctx.arena, p.type, f.generics);
            f.params = ps;
            f.returns = try replaceGenerics(ctx.arena, f.returns, f.generics);
        }
        try chosen.append(ctx.arena, f);
    }
    for (a.all("keep")) |k| {
        const colon = std.mem.indexOfScalar(u8, k, ':');
        const kn = std.mem.trim(u8, if (colon) |c| k[0..c] else k, " ");
        var found = false;
        for (kept.items) |kk| if (std.mem.eql(u8, kk.name, kn)) {
            found = true;
        };
        if (!found) {
            try ctx.err.print("error: --keep {s}: {s} has no function {s}\n", .{ k, source, kn });
            return error.Reported;
        }
    }
    for (wanted) |w| {
        var found = false;
        for (chosen.items) |f| if (std.mem.eql(u8, f.name, w)) {
            found = true;
        };
        if (!found) {
            try ctx.err.print("error: {s} has no portable function {s}\n", .{ source, w });
            return error.Reported;
        }
    }
    if (chosen.items.len == 0) {
        try ctx.err.print("error: no portable functions found in {s}\n", .{source});
        return error.Reported;
    }

    const stem = std.fs.path.stem(source);
    const name = try unit_mod.sanitizeName(ctx.arena, a.get("name") orelse stem);
    const port_dir = try std.fmt.allocPrint(ctx.arena, "zig/{s}", .{name});
    const p = try unit_mod.paths(ctx.arena, name);

    if (!a.has("force")) {
        if (cwd.openDir(ctx.io, port_dir, .{ .iterate = true })) |d| {
            var dd = d;
            defer dd.close(ctx.io);
            var it = dd.iterate();
            if (try it.next(ctx.io) != null) {
                try ctx.err.print("error: {s} is not empty; use --force to regenerate the generated files (port.zig is kept)\n", .{port_dir});
                return error.Reported;
            }
        } else |_| {}
    }

    // Keep tuning fields of an existing unit.
    var u: Unit = .{
        .name = name,
        .lang = @tagName(l),
        .source = source,
        .functions = chosen.items,
        .port_dir = port_dir,
        .wrapper = try lang_mod.wrapperPath(ctx.arena, l, port_dir, name),
        .lib_base = try std.fmt.allocPrint(ctx.arena, "za_{s}", .{name}),
        .interpreter = interpreter,
        .cflags = if (l == .c) &.{ "-O2", "-ffp-contract=off", "-fno-strict-aliasing" } else &.{},
        .module = res.analysis.module,
        .kept = kept.items,
        // Go compares errors by message; other languages by type.
        .compare_messages = l == .go,
    };
    if (unit_mod.load(ctx.arena, ctx.io, p.unit_json)) |old| {
        if (l == .c) u.cflags = old.unit.cflags;
        u.count = old.unit.count;
        u.seed = old.unit.seed;
        u.float_tolerance = old.unit.float_tolerance;
        u.ignore_key_order = old.unit.ignore_key_order;
        u.compare_messages = old.unit.compare_messages;
        u.source_sha256 = old.unit.source_sha256;
        u.cpu = old.unit.cpu;
        u.optimize = old.unit.optimize;
        u.allocator = old.unit.allocator;
        u.batches = old.unit.batches;
        u.pin_clock = old.unit.pin_clock;
    } else |_| {}
    if (a.all("batch").len > 0) u.batches = try parseBatches(ctx, u, a.all("batch")) orelse return error.Reported;

    try unit_mod.save(ctx.arena, ctx.io, u);
    const w = try scaffold.write(ctx.arena, ctx.io, u, l.target(), builtin.zig_version_string);
    try lang_mod.writeWrapper(ctx.arena, ctx.io, ctx.env, l, u);
    if (l == .go) try @import("lang_go.zig").writeDriver(ctx, u);
    if (l.isJvm()) try @import("lang_java.zig").writeDriver(ctx, u);

    try ctx.out.print("unit {s}: {d} function(s) from {s} ({s})\n", .{ name, u.functions.len, source, @tagName(l) });
    for (u.functions) |f| {
        try ctx.out.print("  {s}(", .{f.name});
        for (f.params, 0..) |prm, i| {
            if (i > 0) try ctx.out.writeAll(", ");
            try ctx.out.print("{s}: {s}", .{ prm.name, prm.type });
        }
        try ctx.out.print(") -> {s}\n", .{f.returns});
    }
    for (u.kept) |k| try ctx.out.print("  kept {s}: {s}\n", .{ k.name, k.reason });
    for (res.analysis.risks) |r| try ctx.out.print("  risk {s}:{d} [{s}] {s}\n", .{ source, r.line, r.kind, r.detail });
    try ctx.out.print(
        \\wrote {s}
        \\      {s}/ (port.zig {s})
        \\      {s}
        \\next: zig-anything record {s}
        \\      edit {s}/src/port.zig, then: zig-anything build {s} && zig-anything diff {s}
        \\
    , .{ p.unit_json, port_dir, if (w.created_port) "created" else "kept", u.wrapper, name, port_dir, name, name });
    return 0;
}

/// Parses `FN:PARAM` values. Prints the problem and returns null when a
/// function or parameter is not in the unit, or the language has no batches.
pub fn parseBatches(ctx: Ctx, u: Unit, specs: []const []const u8) !?[]const unit_mod.BatchSpec {
    const l = Lang.fromName(u.lang) orelse return null;
    if (l != .python and l != .js and l != .ruby and l != .php) {
        try ctx.err.print("error: --batch is for Python, JS, Ruby and PHP units (Go and Java callers can run the original on threads; C has no batch class)\n", .{});
        return null;
    }
    var out: std.ArrayList(unit_mod.BatchSpec) = .empty;
    for (specs) |s| {
        const colon = std.mem.indexOfScalar(u8, s, ':') orelse {
            try ctx.err.print("error: --batch {s}: use FUNCTION:PARAMETER\n", .{s});
            return null;
        };
        const b: unit_mod.BatchSpec = .{ .@"fn" = s[0..colon], .param = s[colon + 1 ..] };
        if (unit_mod.batchParam(u, b) == null) {
            try ctx.err.print("error: --batch {s}: the unit has no function {s} with a parameter {s}\n", .{ s, b.@"fn", b.param });
            return null;
        }
        try out.append(ctx.arena, b);
    }
    return out.items;
}

pub fn cmdRefresh(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try parseArgs(ctx, args, &.{"batch"}, &.{});
    var lu = try loadUnit(ctx, try needUnit(ctx, a));
    if (a.all("batch").len > 0) {
        lu.unit.batches = try parseBatches(ctx, lu.unit, a.all("batch")) orelse return error.Reported;
        try unit_mod.save(ctx.arena, ctx.io, lu.unit);
    }
    _ = try scaffold.write(ctx.arena, ctx.io, lu.unit, lu.lang.target(), builtin.zig_version_string);
    try lang_mod.writeWrapper(ctx.arena, ctx.io, ctx.env, lu.lang, lu.unit);
    if (lu.lang == .go) try @import("lang_go.zig").writeDriver(ctx, lu.unit);
    if (lu.lang.isJvm()) try @import("lang_java.zig").writeDriver(ctx, lu.unit);
    try ctx.out.print("refreshed bridge.zig, zart.zig and the wrapper of {s} (port.zig untouched)\n", .{lu.unit.name});
    return 0;
}

// ------------------------------------------------------------ record

/// Generated requests (count per function) plus optional user inputs.
pub fn buildRequests(ctx: Ctx, u: Unit, count: usize, seed: u64, inputs_path: ?[]const u8) !struct { text: []const u8, funcs: []const []const u8, args: []const []const u8 } {
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    var funcs: std.ArrayList([]const u8) = .empty;
    var argl: std.ArrayList([]const u8) = .empty;
    for (u.functions, 0..) |f, fi| {
        var types: std.ArrayList(gen.Type) = .empty;
        for (f.params) |p| try types.append(ctx.arena, try gen.parseType(ctx.arena, p.type));
        var g: gen.Generator = .init(ctx.arena, seed +% fi);
        if (unit_mod.isClass(f)) {
            // Scripts: constructor arguments, then 1 to 8 method calls with
            // generated arguments.
            const inits = try g.cases(types.items, count);
            const pools = try ctx.arena.alloc([]std.json.Array, f.methods.len);
            for (f.methods, pools) |m, *pool| {
                var mt: std.ArrayList(gen.Type) = .empty;
                for (m.params) |p| try mt.append(ctx.arena, try gen.parseType(ctx.arena, p.type));
                pool.* = try g.cases(mt.items, @max(count, 1));
            }
            var prng = std.Random.DefaultPrng.init(seed +% fi +% 0x9e3779b97f4a7c15);
            const r = prng.random();
            for (inits) |ia| {
                var calls: std.json.Array = .init(ctx.arena);
                // Mostly short scripts; a quarter long enough to reach full
                // or empty states.
                const steps = if (r.uintLessThan(u8, 4) == 0) 1 + r.uintLessThan(usize, 32) else 1 + r.uintLessThan(usize, 8);
                if (f.methods.len > 0) for (0..steps) |_| {
                    const mi = r.uintLessThan(usize, f.methods.len);
                    var step: std.json.Array = .init(ctx.arena);
                    try step.append(.{ .string = f.methods[mi].name });
                    try step.append(.{ .array = pools[mi][r.uintLessThan(usize, pools[mi].len)] });
                    try calls.append(.{ .array = step });
                };
                var both: std.json.Array = .init(ctx.arena);
                try both.append(.{ .array = ia });
                try both.append(.{ .array = calls });
                const args_json = try value.render(ctx.arena, .{ .array = both });
                try unit_mod.writeRequest(&aw.writer, f.name, args_json);
                try funcs.append(ctx.arena, f.name);
                try argl.append(ctx.arena, args_json);
            }
            continue;
        }
        const n = if (f.params.len == 0) @min(count, 3) else count;
        const cases = try g.cases(types.items, n);
        // Drop duplicate argument lists.
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (cases) |c| {
            const args_json = try value.render(ctx.arena, .{ .array = c });
            if (seen.contains(args_json)) continue;
            try seen.put(ctx.arena, args_json, {});
            try unit_mod.writeRequest(&aw.writer, f.name, args_json);
            try funcs.append(ctx.arena, f.name);
            try argl.append(ctx.arena, args_json);
        }
    }
    if (inputs_path) |ip| {
        const text = Io.Dir.cwd().readFileAlloc(ctx.io, ip, ctx.arena, .limited(256 << 20)) catch {
            try ctx.err.print("error: cannot read {s}\n", .{ip});
            return error.Reported;
        };
        var it = std.mem.splitScalar(u8, text, '\n');
        var line_no: usize = 0;
        while (it.next()) |line| {
            line_no += 1;
            const tl = std.mem.trim(u8, line, " \r\t");
            if (tl.len == 0 or tl[0] == '#') continue;
            const v = value.parse(ctx.arena, tl) catch {
                try ctx.err.print("error: {s}:{d}: not JSON\n", .{ ip, line_no });
                return error.Reported;
            };
            const f = if (v == .object) v.object.get("fn") else null;
            const ar = if (v == .object) v.object.get("args") else null;
            if (f == null or f.? != .string or ar == null or ar.? != .array) {
                try ctx.err.print("error: {s}:{d}: need {{\"fn\":\"name\",\"args\":[...]}}\n", .{ ip, line_no });
                return error.Reported;
            }
            const args_json = try value.render(ctx.arena, ar.?);
            if (v.object.get("kwargs")) |kw| {
                if (kw != .object or !std.mem.eql(u8, u.lang, "python")) {
                    try ctx.err.print("error: {s}:{d}: \"kwargs\" (an object) is for Python units\n", .{ ip, line_no });
                    return error.Reported;
                }
                try unit_mod.writeRequestKw(&aw.writer, f.?.string, args_json, try value.render(ctx.arena, kw));
            } else try unit_mod.writeRequest(&aw.writer, f.?.string, args_json);
            try funcs.append(ctx.arena, f.?.string);
            try argl.append(ctx.arena, args_json);
        }
    }
    return .{ .text = aw.written(), .funcs = funcs.items, .args = argl.items };
}

/// Splits {"args":[...], ...outcome} (a bound keyword request) into the
/// args text and the outcome without them.
fn boundArgs(arena: Allocator, outcome_json: []const u8) !struct { args: ?[]const u8, outcome: []const u8 } {
    if (std.mem.indexOf(u8, outcome_json, "\"args\"") == null) return .{ .args = null, .outcome = outcome_json };
    var v = value.parse(arena, outcome_json) catch return .{ .args = null, .outcome = outcome_json };
    if (v != .object) return .{ .args = null, .outcome = outcome_json };
    const a = v.object.get("args") orelse return .{ .args = null, .outcome = outcome_json };
    _ = v.object.orderedRemove("args");
    return .{ .args = try value.render(arena, a), .outcome = try value.render(arena, v) };
}

pub fn cmdRecord(ctx: Ctx, args: []const []const u8) !u8 {
    const fromtests = @import("fromtests.zig");
    const split = fromtests.splitDashDash(args);
    const a = try parseArgs(ctx, split.opts, &.{ "count", "seed", "inputs", "module", "resolve-from", "node-args" }, &.{ "from-tests", "pin-clock", "no-pin-clock" });
    const lu = try loadUnit(ctx, try needUnit(ctx, a));
    var u = lu.unit;
    if (a.get("module") != null or a.get("resolve-from") != null or a.get("node-args") != null) {
        if (lu.lang != .js) {
            try ctx.err.writeAll("error: --module, --resolve-from and --node-args are for JS units\n");
            return error.Reported;
        }
        if (a.get("module")) |m| u.js_module = if (m.len == 0) null else m;
        if (a.get("resolve-from")) |r| u.resolve_from = if (r.len == 0) null else r;
        if (a.get("node-args")) |na| {
            var parts: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, na, ' ');
            while (it.next()) |p| try parts.append(ctx.arena, p);
            u.node_args = parts.items;
        }
        // Saved: diff, bench and fuzz run the same way.
        try unit_mod.save(ctx.arena, ctx.io, u);
    }
    if (a.has("pin-clock") or a.has("no-pin-clock")) {
        if (lu.lang != .python and lu.lang != .js) {
            try ctx.err.print("error: --pin-clock is for Python and JS units\n", .{});
            return error.Reported;
        }
        u.pin_clock = a.has("pin-clock");
        // The drivers read it from unit.json.
        try unit_mod.save(ctx.arena, ctx.io, u);
    }
    u.count = try a.int(u32, "count", u.count);
    u.seed = try a.int(u64, "seed", u.seed);

    var inputs_path = a.get("inputs");
    if (a.has("from-tests")) {
        const command = split.command orelse {
            try ctx.err.writeAll("error: give the test command after `--`: record <unit> --from-tests -- python3 -m pytest\n");
            return error.Usage;
        };
        if (command.len == 0) return error.Usage;
        const traced = try fromtests.trace(ctx, u, lu.lang, command);
        const n = std.mem.count(u8, traced, "\n");
        try ctx.out.print("traced {d} distinct call(s) of {s} from `{s}`\n", .{ n, u.name, try std.mem.join(ctx.arena, " ", command) });
        // Traced calls join any --inputs file.
        const extra = if (inputs_path) |p| Io.Dir.cwd().readFileAlloc(ctx.io, p, ctx.arena, .limited(256 << 20)) catch "" else "";
        const merged = try std.fs.path.join(ctx.arena, &.{ lu.paths.dir, "from-tests.jsonl" });
        try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = merged, .data = try std.mem.concat(ctx.arena, u8, &.{ extra, if (extra.len > 0 and extra[extra.len - 1] != '\n') "\n" else "", traced }) });
        inputs_path = merged;
    } else if (split.command != null) {
        try ctx.err.writeAll("error: a command after `--` needs --from-tests\n");
        return error.Usage;
    }

    const req = try buildRequests(ctx, u, u.count, u.seed, inputs_path);
    const env: []const [2][]const u8 = &.{.{ "ZIG_ANYTHING_IMPORTING", "1" }};
    const run1 = try runDriver(ctx, lu.lang, u, lu.paths.unit_json, "original", req.text, req.funcs.len, env);
    const run2 = try runDriver(ctx, lu.lang, u, lu.paths.unit_json, "original", req.text, req.funcs.len, env);

    var aw: Io.Writer.Allocating = .init(ctx.arena);
    var flaky: usize = 0;
    var errors: usize = 0;
    for (req.funcs, req.args, run1, run2) |f, ar0, o1_raw, o2_raw| {
        // A keyword request comes back with the bound "args": the case keeps those.
        const b1 = try boundArgs(ctx.arena, o1_raw);
        const b2 = try boundArgs(ctx.arena, o2_raw);
        const ar = b1.args orelse ar0;
        const o1 = b1.outcome;
        const v1 = try value.outcome(try value.parse(ctx.arena, o1));
        const v2 = try value.outcome(try value.parse(ctx.arena, b2.outcome));
        const same = value.outcomesEqual(v1, v2, .{ .messages = true });
        if (!same) flaky += 1;
        if (v1 != .ok) errors += 1;
        try unit_mod.writeCase(&aw.writer, f, ar, o1, !same);
    }
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = lu.paths.cases, .data = aw.written() });
    u.source_sha256 = try sourceSha(ctx, u);
    try unit_mod.save(ctx.arena, ctx.io, u);
    try ctx.out.print("recorded {d} cases for {s} in {s} ({d} raise or crash, {d} flaky)\n", .{ req.funcs.len, u.name, lu.paths.cases, errors, flaky });
    return 0;
}

// ------------------------------------------------------------ build

pub fn zigExe(env: *const std.process.Environ.Map) []const u8 {
    return env.get("ZIG") orelse "zig";
}

/// The unit's optimize mode, or `default` when unit.json does not set one.
pub fn optimizeFor(u: Unit, default: []const u8) []const u8 {
    return u.optimize orelse default;
}

pub fn buildPort(ctx: Ctx, u: Unit, l: Lang, optimize: []const u8) !bool {
    // The allocator is chosen in the generated bridge.zig; say so when
    // unit.json changed it and the scaffold was not refreshed.
    if (Io.Dir.cwd().readFileAlloc(ctx.io, try std.fs.path.join(ctx.arena, &.{ u.port_dir, "src", "bridge.zig" }), ctx.arena, .limited(1 << 20))) |bz| {
        const want = try std.fmt.allocPrint(ctx.arena, "zart.AllocatorKind = .{s};", .{u.allocator});
        if (std.mem.indexOf(u8, bz, want) == null and !(std.mem.eql(u8, u.allocator, "smp") and std.mem.indexOf(u8, bz, "zart_allocator") == null)) {
            try ctx.err.print("warning: {s}/src/bridge.zig does not use allocator \"{s}\" from unit.json; run `zig-anything refresh {s}`\n", .{ u.port_dir, u.allocator, u.name });
        }
    } else |_| {}
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{ zigExe(ctx.env), "build", try std.fmt.allocPrint(ctx.arena, "-Doptimize={s}", .{optimize}) });
    // wasm32 builds pick their own target; -Dcpu would replace it with the
    // host's, so it only applies to native libraries.
    if (u.cpu) |cpu| if (l.target() == .native) {
        try argv.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "-Dcpu={s}", .{cpu}));
    } else if (try hasNapiOptions(ctx, u)) {
        // The Node-API addon of a JS unit is a native library.
        try argv.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "-Dnapi-cpu={s}", .{cpu}));
    };
    const r = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = argv.items, .cwd = u.port_dir }) catch |e| switch (e) {
        error.CommandNotFound => {
            try ctx.err.writeAll("error: cannot run zig (set ZIG or put zig on PATH)\n");
            return error.Reported;
        },
        else => return e,
    };
    if (!r.ok()) {
        try ctx.err.print("error: zig build failed in {s}\n{s}\n", .{ u.port_dir, r.stderr });
        return false;
    }
    const lib = try scaffold.libPath(ctx.arena, u, l.target());
    if (Io.Dir.cwd().statFile(ctx.io, lib, .{})) |_| {} else |_| {
        try ctx.err.print("error: build finished but {s} is missing\n", .{lib});
        return false;
    }
    if (l == .go) try @import("lang_go.zig").afterBuild(ctx, u);
    if (l.isJvm()) try @import("lang_java.zig").afterBuild(ctx, u);
    if (l == .ruby) try @import("lang_ruby.zig").afterBuild(ctx, u);
    if (l == .php) try @import("lang_php.zig").afterBuild(ctx, u);
    return true;
}

/// The unit's build.zig takes -Dnapi-target and -Dnapi-cpu (scaffolds
/// from before them do not, until `refresh`).
pub fn hasNapiOptions(ctx: Ctx, u: Unit) !bool {
    const bz = Io.Dir.cwd().readFileAlloc(ctx.io, try std.fs.path.join(ctx.arena, &.{ u.port_dir, "build.zig" }), ctx.arena, .limited(1 << 20)) catch return false;
    return std.mem.indexOf(u8, bz, "\"napi-target\"") != null;
}

/// Builds the Node-API addon of a JS unit for `triple` (a zig target) into
/// <port>/<prefix>/lib. Returns false (reported) when the build fails.
pub fn buildNapi(ctx: Ctx, u: Unit, optimize: []const u8, triple: []const u8, cpu: []const u8, prefix: []const u8) !bool {
    const argv = [_][]const u8{
        zigExe(ctx.env),
        "build",
        try std.fmt.allocPrint(ctx.arena, "-Doptimize={s}", .{optimize}),
        try std.fmt.allocPrint(ctx.arena, "-Dnapi-target={s}", .{triple}),
        try std.fmt.allocPrint(ctx.arena, "-Dnapi-cpu={s}", .{cpu}),
        "--prefix",
        prefix,
    };
    const r = try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &argv, .cwd = u.port_dir });
    if (!r.ok()) {
        try ctx.err.print("error: zig build of the Node-API addon for {s} failed in {s}\n{s}\n", .{ triple, u.port_dir, r.stderr });
        return false;
    }
    return true;
}

pub fn cmdBuild(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try parseArgs(ctx, args, &.{ "optimize", "cpu" }, &.{});
    const lu = try loadUnit(ctx, try needUnit(ctx, a));
    var u = lu.unit;
    if (a.get("cpu")) |c| u.cpu = c;
    const ok = try buildPort(ctx, u, lu.lang, a.get("optimize") orelse optimizeFor(u, "ReleaseSafe"));
    if (!ok) return 1;
    try ctx.out.print("built {s}\n", .{try scaffold.libPath(ctx.arena, lu.unit, lu.lang.target())});
    return 0;
}

// ------------------------------------------------------------ diff

pub const Mismatch = struct {
    func: []const u8,
    args: []const u8,
    expected: []const u8,
    actual: []const u8,
};

pub const DiffResult = struct {
    total: usize,
    passed: usize,
    skipped_flaky: usize,
    mismatches: []const Mismatch,
    by_function: []const struct { func: []const u8, total: usize, failed: usize },
};

/// Runs the cases through the port (via the wrapper) and compares.
pub fn diffCases(ctx: Ctx, u: Unit, l: Lang, unit_json: []const u8, cases: []const unit_mod.Case, opts: value.CompareOptions) !DiffResult {
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    var used: std.ArrayList(unit_mod.Case) = .empty;
    var skipped: usize = 0;
    for (cases) |c| {
        if (c.flaky) {
            skipped += 1;
            continue;
        }
        try unit_mod.writeRequest(&aw.writer, c.func, c.args);
        try used.append(ctx.arena, c);
    }
    const lines = if (used.items.len == 0) &[_][]const u8{} else try runDriver(ctx, l, u, unit_json, "port", aw.written(), used.items.len, &.{});

    var mism: std.ArrayList(Mismatch) = .empty;
    var per: std.StringArrayHashMapUnmanaged([2]usize) = .empty;
    for (used.items, lines) |c, line| {
        const got = try value.outcome(try value.parse(ctx.arena, line));
        const gop = try per.getOrPut(ctx.arena, c.func);
        if (!gop.found_existing) gop.value_ptr.* = .{ 0, 0 };
        gop.value_ptr.*[0] += 1;
        if (!value.outcomesEqual(c.outcome, got, opts)) {
            gop.value_ptr.*[1] += 1;
            try mism.append(ctx.arena, .{
                .func = c.func,
                .args = c.args,
                .expected = try value.renderOutcome(ctx.arena, c.outcome),
                .actual = try value.renderOutcome(ctx.arena, got),
            });
        }
    }
    const ByF = @typeInfo(@FieldType(DiffResult, "by_function")).pointer.child;
    var byf: std.ArrayList(ByF) = .empty;
    var it = per.iterator();
    while (it.next()) |e| try byf.append(ctx.arena, .{ .func = e.key_ptr.*, .total = e.value_ptr.*[0], .failed = e.value_ptr.*[1] });
    return .{
        .total = used.items.len,
        .passed = used.items.len - mism.items.len,
        .skipped_flaky = skipped,
        .mismatches = mism.items,
        .by_function = byf.items,
    };
}

pub fn compareOptions(u: Unit, a: Args) !value.CompareOptions {
    return .{
        .values = .{
            .float_tolerance = try a.float("float-tolerance", u.float_tolerance),
            .ignore_key_order = u.ignore_key_order or a.has("ignore-key-order"),
        },
        .messages = u.compare_messages or a.has("messages"),
    };
}

pub const Staleness = enum { fresh, stale, unrecorded };

/// SHA-256 of the source without the zig-anything enable block.
pub fn sourceSha(ctx: Ctx, u: Unit) ![]const u8 {
    const l = Lang.fromName(u.lang) orelse return unit_mod.sha256File(ctx.arena, ctx.io, u.source);
    const text = try lang_mod.strippedSource(ctx.arena, ctx.io, l, u);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return ctx.arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

pub fn staleness(ctx: Ctx, u: Unit) !Staleness {
    if (u.source_sha256.len == 0) return .unrecorded;
    const now = try sourceSha(ctx, u);
    return if (std.mem.eql(u8, now, u.source_sha256)) .fresh else .stale;
}

pub fn cmdDiff(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try parseArgs(ctx, args, &.{ "float-tolerance", "max" }, &.{ "ignore-key-order", "messages", "json", "no-build" });
    const lu = try loadUnit(ctx, try needUnit(ctx, a));
    const u = lu.unit;
    switch (try staleness(ctx, u)) {
        .unrecorded => {
            try ctx.err.print("error: {s} has no recording; run `zig-anything record {s}`\n", .{ u.name, u.name });
            return 2;
        },
        .stale => {
            try ctx.err.print("error: the recording of {s} is stale: {s} changed since `record`. Record again.\n", .{ u.name, u.source });
            return 1;
        },
        .fresh => {},
    }
    if (!a.has("no-build")) {
        if (!try buildPort(ctx, u, lu.lang, optimizeFor(u, "ReleaseSafe"))) return 1;
    }
    const cases = unit_mod.readCases(ctx.arena, ctx.io, lu.paths.cases) catch |e| switch (e) {
        error.NoCases => {
            try ctx.err.print("error: no cases at {s}\n", .{lu.paths.cases});
            return 2;
        },
        else => return e,
    };
    const opts = try compareOptions(u, a);
    const res = try diffCases(ctx, u, lu.lang, lu.paths.unit_json, cases, opts);
    try writeDiffJson(ctx, u, lu.paths.diff, res);

    if (a.has("json")) {
        try std.json.Stringify.value(res, .{}, ctx.out);
        try ctx.out.writeByte('\n');
    } else {
        const max = try a.int(usize, "max", 10);
        for (res.mismatches[0..@min(max, res.mismatches.len)]) |m| {
            try ctx.out.print("MISMATCH {s}({s})\n  original: {s}\n  port:     {s}\n", .{ m.func, inner(m.args), m.expected, m.actual });
        }
        if (res.mismatches.len > max) try ctx.out.print("... and {d} more (see {s})\n", .{ res.mismatches.len - max, lu.paths.diff });
        for (res.by_function) |b| try ctx.out.print("  {s}: {d}/{d}\n", .{ b.func, b.total - b.failed, b.total });
        try ctx.out.print("{s}: {d}/{d} cases match", .{ u.name, res.passed, res.total });
        if (res.skipped_flaky > 0) try ctx.out.print(" ({d} flaky skipped)", .{res.skipped_flaky});
        try ctx.out.writeByte('\n');
    }
    return if (res.mismatches.len == 0) 0 else 1;
}

fn inner(args_json: []const u8) []const u8 {
    if (args_json.len >= 2 and args_json[0] == '[') return args_json[1 .. args_json.len - 1];
    return args_json;
}

pub fn writeDiffJson(ctx: Ctx, u: Unit, path: []const u8, res: DiffResult) !void {
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    const first = res.mismatches[0..@min(res.mismatches.len, 50)];
    try std.json.Stringify.value(.{
        .schema = "zig-anything/diff@1",
        .unit = u.name,
        .source_sha256 = u.source_sha256,
        .pass = res.mismatches.len == 0 and res.total > 0,
        .total = res.total,
        .passed = res.passed,
        .failed = res.mismatches.len,
        .skipped_flaky = res.skipped_flaky,
        .by_function = res.by_function,
        .mismatches = first,
    }, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.writeByte('\n');
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = aw.written() });
}

/// True when the last diff passed against the current source.
pub fn lastDiffPassed(ctx: Ctx, u: Unit, diff_path: []const u8) !bool {
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, diff_path, ctx.arena, .limited(64 << 20)) catch return false;
    const D = struct { pass: bool = false, source_sha256: []const u8 = "" };
    const d = std.json.parseFromSliceLeaky(D, ctx.arena, text, .{ .ignore_unknown_fields = true }) catch return false;
    if (!d.pass) return false;
    return std.mem.eql(u8, d.source_sha256, u.source_sha256) and (try staleness(ctx, u)) == .fresh;
}

// ------------------------------------------------------------ enable / disable

pub fn cmdEnable(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try parseArgs(ctx, args, &.{}, &.{"force"});
    const lu = try loadUnit(ctx, try needUnit(ctx, a));
    if (!lang_mod.supportsEnable(lu.lang)) {
        try ctx.err.print("error: enable is not available for {s} units. Link {s} (or use {s}) instead.\n", .{ @tagName(lu.lang), try scaffold.libPath(ctx.arena, lu.unit, lu.lang.target()), lu.unit.wrapper });
        return 2;
    }
    if (!a.has("force") and !try lastDiffPassed(ctx, lu.unit, lu.paths.diff)) {
        try ctx.err.print("error: the last diff of {s} did not pass (or is out of date). Run `zig-anything diff {s}`, or pass --force.\n", .{ lu.unit.name, lu.unit.name });
        return 1;
    }
    lang_mod.enable(ctx.arena, ctx.io, ctx.env, lu.lang, lu.unit) catch |e| switch (e) {
        error.NotRebindable => {
            try ctx.err.print("error: enable needs `export function` declarations in {s}; `export const` bindings cannot be reassigned. Import {s} instead.\n", .{ lu.unit.source, lu.unit.wrapper });
            return 2;
        },
        error.AlreadyEnabled => {
            try ctx.out.print("{s} is already enabled in {s}\n", .{ lu.unit.name, lu.unit.source });
            return 0;
        },
        else => return e,
    };
    try ctx.out.print("enabled {s}: {s} now calls the Zig port (ZIG_ANYTHING_MODE=old|shadow|new, default new; ZIG_ANYTHING_UNIT_{s}=original to switch off; read when the wrapper loads)\n", .{ lu.unit.name, lu.unit.source, try std.ascii.allocUpperString(ctx.arena, lu.unit.name) });
    return 0;
}

pub fn cmdDisable(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try parseArgs(ctx, args, &.{}, &.{});
    const lu = try loadUnit(ctx, try needUnit(ctx, a));
    lang_mod.disable(ctx.arena, ctx.io, lu.lang, lu.unit) catch |e| switch (e) {
        error.NotEnabled => {
            try ctx.out.print("{s} is not enabled\n", .{lu.unit.name});
            return 0;
        },
        else => return e,
    };
    try ctx.out.print("disabled {s}: removed the zig-anything block from {s}\n", .{ lu.unit.name, lu.unit.source });
    return 0;
}
