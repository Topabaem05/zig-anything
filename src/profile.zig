//! `profile -- <command...>`: runs a real workload under the language's
//! profiler and says where the time goes and what to port first.
//!
//!   Python  cProfile (calls, self and inclusive time, callers)
//!   Node    --cpu-prof (sampled: self and inclusive time, callers)
//!   Ruby    a TracePoint tracer (calls, self and inclusive time, callers)
//!
//! Lists the functions of files under the current folder by inclusive time,
//! marks the ones `bridge` can port, picks the outermost portable one, and
//! says when to batch it: many short calls from one caller. It also flags
//! time spent in compiled code and time spent waiting (sleep, I/O, child
//! processes), which a port does not shorten. Writes
//! zig-anything/profile.json.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const exec = @import("exec.zig");
const lang_mod = @import("lang.zig");
const Lang = lang_mod.Lang;
const unit_mod = @import("unit.zig");
const unitcmd = @import("unitcmd.zig");
const Ctx = unitcmd.Ctx;

const helper_py = @embedFile("lang/profile/za_profile.py");
const helper_node = @embedFile("lang/profile/za_profile_node.mjs");
const helper_rb = @embedFile("lang/profile/za_profile.rb");

pub const Caller = struct { name: []const u8, file: []const u8 = "", line: u32 = 0, calls: ?u64 = null, time: f64 = 0 };
pub const Func = struct {
    name: []const u8,
    file: []const u8,
    line: u32 = 0,
    calls: ?u64 = null,
    self: f64 = 0,
    incl: f64 = 0,
    callers: []const Caller = &.{},
};
pub const Raw = struct {
    lang: []const u8,
    wall: f64,
    cpu: ?f64 = null,
    exit: i64 = 0,
    functions: []Func,
    native: []const struct { name: []const u8, self: f64, calls: ?u64 = null } = &.{},
};

pub const Hot = struct {
    name: []const u8,
    file: []const u8,
    line: u32,
    calls: ?u64,
    self_s: f64,
    incl_s: f64,
    share: f64,
    portable: bool,
    /// Why a portable function is not suggested first.
    note: ?[]const u8 = null,
    top_caller: ?[]const u8 = null,
    batch: ?[]const u8 = null,
};

fn langOf(cmd0: []const u8) ?Lang {
    const base = std.fs.path.basename(cmd0);
    if (std.mem.startsWith(u8, base, "python")) return .python;
    if (std.mem.eql(u8, base, "node") or std.mem.eql(u8, base, "nodejs")) return .js;
    if (std.mem.eql(u8, base, "ruby")) return .ruby;
    return Lang.detect(base);
}

/// Bare method name: "Shellwords.shellescape" -> "shellescape".
fn bareName(name: []const u8) []const u8 {
    const i = std.mem.lastIndexOfAny(u8, name, ".#") orelse return name;
    return name[i + 1 ..];
}

fn relPath(ctx: Ctx, root: []const u8, p: []const u8) []const u8 {
    _ = ctx;
    if (std.mem.startsWith(u8, p, root) and p.len > root.len and p[root.len] == '/') return p[root.len + 1 ..];
    return p;
}

fn seconds(start: Io.Timestamp, io: Io) f64 {
    const d = start.durationTo(Io.Timestamp.now(io, .awake));
    return @as(f64, @floatFromInt(d.nanoseconds)) / 1e9;
}

fn runWorkload(ctx: Ctx, l: Lang, command: []const []const u8, dir: []const u8, out_json: []const u8) !?exec.Result {
    const cwd = Io.Dir.cwd();
    const abs_dir = try cwd.realPathFileAlloc(ctx.io, dir, ctx.arena);
    var argv: std.ArrayList([]const u8) = .empty;
    var env: std.ArrayList([2][]const u8) = .empty;
    const rest = command[1..];
    switch (l) {
        .python => {
            const h = try std.fs.path.join(ctx.arena, &.{ abs_dir, "za_profile.py" });
            try cwd.writeFile(ctx.io, .{ .sub_path = h, .data = helper_py });
            try argv.appendSlice(ctx.arena, &.{ command[0], h, out_json });
            try argv.appendSlice(ctx.arena, rest);
        },
        .ruby => {
            const h = try std.fs.path.join(ctx.arena, &.{ abs_dir, "za_profile.rb" });
            try cwd.writeFile(ctx.io, .{ .sub_path = h, .data = helper_rb });
            try argv.appendSlice(ctx.arena, &.{ command[0], try std.fmt.allocPrint(ctx.arena, "-r{s}", .{h}) });
            try argv.appendSlice(ctx.arena, rest);
            try env.append(ctx.arena, .{ "ZIG_ANYTHING_PROFILE_OUT", out_json });
        },
        .js => {
            const prof_dir = try std.fs.path.join(ctx.arena, &.{ abs_dir, "cpuprof" });
            cwd.deleteTree(ctx.io, prof_dir) catch {};
            try cwd.createDirPath(ctx.io, prof_dir);
            try argv.appendSlice(ctx.arena, &.{ command[0], "--cpu-prof", try std.fmt.allocPrint(ctx.arena, "--cpu-prof-dir={s}", .{prof_dir}), "--cpu-prof-interval=200" });
            try argv.appendSlice(ctx.arena, rest);
            const start = Io.Timestamp.now(ctx.io, .awake);
            const r = try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = argv.items });
            const wall = seconds(start, ctx.io);
            const code: i64 = if (r.term == .exited) r.term.exited else 1;
            const h = try std.fs.path.join(ctx.arena, &.{ abs_dir, "za_profile_node.mjs" });
            try cwd.writeFile(ctx.io, .{ .sub_path = h, .data = helper_node });
            const s = try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ command[0], h, prof_dir, out_json, try std.fmt.allocPrint(ctx.arena, "{d}", .{wall}), try std.fmt.allocPrint(ctx.arena, "{d}", .{code}) } });
            if (!s.ok()) {
                try ctx.err.print("error: reading the CPU profile failed\n{s}{s}\n", .{ r.stderr, s.stderr });
                return null;
            }
            return r;
        },
        else => {
            try ctx.err.print("error: profile supports Python, Node and Ruby commands; {s} units are timed with `bench`\n", .{@tagName(l)});
            return null;
        },
    }
    return try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = argv.items, .env = env.items });
}

const Portable = struct { names: []const []const u8, first_params: []const []const u8, arity: []const usize };

/// Functions `bridge` can port in `file` (cached per file).
fn portableIn(ctx: Ctx, cache: *std.StringHashMapUnmanaged(Portable), l: Lang, file: []const u8, interpreter: []const u8) !Portable {
    if (cache.get(file)) |p| return p;
    var p: Portable = .{ .names = &.{}, .first_params = &.{}, .arity = &.{} };
    const exists = if (Io.Dir.cwd().statFile(ctx.io, file, .{})) |_| true else |_| false;
    if (exists and Lang.detect(file) == l) {
        // The analyzer's complaints belong to `analyze`, not to the profile.
        var discard: Io.Writer.Discarding = .init(&.{});
        var quiet = ctx;
        quiet.err = &discard.writer;
        if (unitcmd.analyzeSource(quiet, l, file, interpreter)) |res| {
            var names: std.ArrayList([]const u8) = .empty;
            var params: std.ArrayList([]const u8) = .empty;
            var arity: std.ArrayList(usize) = .empty;
            for (res.analysis.functions) |f| {
                try names.append(ctx.arena, f.name);
                try params.append(ctx.arena, if (f.params.len > 0) f.params[0].name else "");
                try arity.append(ctx.arena, f.params.len);
            }
            p = .{ .names = names.items, .first_params = params.items, .arity = arity.items };
        } else |_| {}
    }
    try cache.put(ctx.arena, file, p);
    return p;
}

pub fn cmdProfile(ctx: Ctx, args: []const []const u8) !u8 {
    const split = @import("frontdoor.zig").splitCommand(args) orelse {
        try ctx.err.writeAll("error: give the workload after `--`: zig-anything profile -- python3 app.py\n");
        return error.Usage;
    };
    const a = try unitcmd.parseArgs(ctx, split.opts, &.{ "top", "min-share" }, &.{"json"});
    const top = try a.int(usize, "top", 10);
    const min_share = @as(f64, @floatFromInt(try a.int(u32, "min-share", 5))) / 100;
    const l = langOf(split.command[0]) orelse {
        try ctx.err.print("error: cannot tell the language of `{s}`; run it with python3, node or ruby\n", .{split.command[0]});
        return 2;
    };
    // `./app.py` style: run the script with the language's interpreter.
    var command = split.command;
    if (Lang.detect(command[0]) != null) {
        command = try std.mem.concat(ctx.arena, []const u8, &.{ &.{l.defaultInterpreter()}, split.command });
    }

    const cwd = Io.Dir.cwd();
    const dir = try std.fs.path.join(ctx.arena, &.{ unit_mod.root_dir, ".cache", "profile" });
    cwd.deleteTree(ctx.io, dir) catch {};
    try cwd.createDirPath(ctx.io, dir);
    const out_json = try std.fs.path.join(ctx.arena, &.{ try cwd.realPathFileAlloc(ctx.io, dir, ctx.arena), "raw.json" });
    const r = try runWorkload(ctx, l, command, dir, out_json) orelse return 1;
    const text = cwd.readFileAlloc(ctx.io, out_json, ctx.arena, .limited(256 << 20)) catch {
        try ctx.err.print("error: the profiler wrote no result; the program output was:\n{s}\n", .{r.stderr});
        return 1;
    };
    const raw = try std.json.parseFromSliceLeaky(Raw, ctx.arena, text, .{ .ignore_unknown_fields = true });
    const root = try cwd.realPathFileAlloc(ctx.io, ".", ctx.arena);

    std.mem.sort(Func, raw.functions, {}, struct {
        fn lt(_: void, x: Func, y: Func) bool {
            return x.incl > y.incl;
        }
    }.lt);
    // The script the command runs (its functions run when it is imported).
    var entry: ?[]const u8 = null;
    for (command[1..]) |x| if (Lang.detect(x) == l) {
        entry = relPath(ctx, root, cwd.realPathFileAlloc(ctx.io, x, ctx.arena) catch x);
        break;
    } else if (x.len > 0 and x[0] != '-') break;
    var cache: std.StringHashMapUnmanaged(Portable) = .empty;
    var hot: std.ArrayList(Hot) = .empty;
    const wall = @max(raw.wall, 1e-9);
    for (raw.functions) |f| {
        if (hot.items.len >= 200) break;
        const share = f.incl / wall;
        if (share < min_share / 4) break;
        const rel = relPath(ctx, root, f.file);
        const bare = bareName(f.name);
        const p = try portableIn(ctx, &cache, l, rel, command[0]);
        var portable = false;
        var first_param: []const u8 = "";
        var arity: usize = 0;
        for (p.names, p.first_params, p.arity) |n, fp, ar| if (std.mem.eql(u8, n, bare)) {
            portable = true;
            first_param = fp;
            arity = ar;
        };
        var h: Hot = .{ .name = f.name, .file = rel, .line = f.line, .calls = f.calls, .self_s = f.self, .incl_s = f.incl, .share = share, .portable = portable };
        if (portable and arity == 0) {
            h.note = "takes no arguments: nothing to record";
        } else if (portable and entry != null and std.mem.eql(u8, rel, entry.?)) {
            h.note = "in the entry script, which recording would run; move it to a module first";
        }
        if (f.callers.len > 0) h.top_caller = f.callers[0].name;
        // Many short calls from one caller: crossing the bridge per call would
        // cost more than the work, so batch the loop.
        if (portable and h.note == null and first_param.len > 0 and share >= min_share) {
            const many = if (f.calls) |c| c >= 1000 and f.incl / @as(f64, @floatFromInt(c)) < 100e-6 else true;
            if (many) h.batch = try std.fmt.allocPrint(ctx.arena, "{s}:{s}", .{ bare, first_param });
        }
        try hot.append(ctx.arena, h);
    }
    var pick: ?Hot = null;
    for (hot.items) |h| if (h.portable and h.note == null and h.share >= min_share) {
        pick = h;
        break;
    };
    // Heavy compiled calls (numpy, numba, C extensions: 50 µs or more per
    // call) are work a port does not speed up. Many tiny built-in calls are
    // interpreter overhead, which a port does remove.
    var native_s: f64 = 0;
    var native_top: []const u8 = "";
    for (raw.native) |n| if (n.calls) |c| if (c > 0 and n.self / @as(f64, @floatFromInt(c)) >= 50e-6) {
        if (native_top.len == 0) native_top = n.name;
        native_s += n.self;
    };
    const waiting: f64 = if (raw.cpu) |c| @max(0, raw.wall - c) else 0;
    // Blocking calls (waitpid, sleep) show as long compiled calls too.
    native_s = @max(0, native_s - waiting);
    const shown = hot.items[0..@min(top, hot.items.len)];

    var aw: Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(.{
        .schema = "zig-anything/profile@1",
        .command = command,
        .lang = @tagName(l),
        .wall_s = raw.wall,
        .cpu_s = raw.cpu,
        .exit = raw.exit,
        .hot = shown,
        .pick = pick,
        .compiled_s = native_s,
        .waiting_s = waiting,
    }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &aw.writer);
    try aw.writer.writeByte('\n');
    try cwd.writeFile(ctx.io, .{ .sub_path = try std.fs.path.join(ctx.arena, &.{ unit_mod.root_dir, "profile.json" }), .data = aw.written() });
    if (a.has("json")) {
        try ctx.out.writeAll(aw.written());
        return 0;
    }

    try ctx.out.print("profile of `{s}` ({s}): {d:.3} s", .{ try std.mem.join(ctx.arena, " ", command), @tagName(l), raw.wall });
    if (raw.exit != 0) try ctx.out.print(", exit {d}", .{raw.exit});
    try ctx.out.writeAll("\n\n  share   inclusive      self     calls  function (file:line)\n");
    for (shown) |h| {
        var cb: [24]u8 = undefined;
        const calls: []const u8 = if (h.calls) |c| std.fmt.bufPrint(&cb, "{d}", .{c}) catch "?" else "-";
        try ctx.out.print("  {d:>4.1}%  {d:>8.3} s  {d:>6.3} s  {s:>8}  {s} ({s}:{d}){s}\n", .{ h.share * 100, h.incl_s, h.self_s, calls, h.name, h.file, h.line, if (h.portable and h.note == null) "  [portable]" else "" });
        if (h.note) |n| try ctx.out.print("{s:>39}portable, but {s}\n", .{ "", n });
        if (h.top_caller) |c| try ctx.out.print("{s:>39}called by {s}\n", .{ "", c });
    }
    if (hot.items.len == 0) try ctx.out.writeAll("  (no function of a file under this folder took measurable time)\n");
    try ctx.out.writeAll("\n");
    if (pick) |p| {
        if (hot.items.len > shown.len) try ctx.out.print("  ... {d} more (--top N)\n\n", .{hot.items.len - shown.len});
        try ctx.out.print("port first: {s} ({s}:{d}), {d:.0}% of the run\n", .{ p.name, p.file, p.line, p.share * 100 });
        if (p.batch) |b| {
            try ctx.out.print("  it is called many times{s}{s}: batch the loop instead of each call\n", .{ if (p.top_caller != null) " by " else "", p.top_caller orelse "" });
            try ctx.out.print("  zig-anything bridge {s} --fn {s} --batch {s}\n", .{ p.file, bareName(p.name), b });
        } else {
            try ctx.out.print("  zig-anything bridge {s} --fn {s}\n", .{ p.file, bareName(p.name) });
        }
    } else if (hot.items.len > 0) {
        try ctx.out.print("no portable function takes {d}% or more of the run (`zig-anything analyze <file>` says why a function is not portable)\n", .{@as(u32, @intFromFloat(min_share * 100))});
    }
    if (native_s / wall >= 0.3) {
        try ctx.out.print("note: {d:.0}% of the run is already compiled code ({s}, ...); a Zig port gains little there\n", .{ native_s / wall * 100, native_top });
    }
    if (waiting / wall >= 0.3) {
        try ctx.out.print("note: the run waits {d:.2} s of {d:.2} s (sleep, I/O, child processes); porting does not shorten that\n", .{ waiting, raw.wall });
    }
    return 0;
}

test "bare names and languages" {
    try std.testing.expectEqualStrings("shellescape", bareName("Shellwords.shellescape"));
    try std.testing.expectEqualStrings("run", bareName("Foo#run"));
    try std.testing.expectEqualStrings("slug", bareName("slug"));
    try std.testing.expectEqual(Lang.python, langOf("/usr/bin/python3.12").?);
    try std.testing.expectEqual(Lang.js, langOf("node").?);
    try std.testing.expectEqual(Lang.ruby, langOf("app.rb").?);
}
