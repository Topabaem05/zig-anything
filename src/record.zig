//! `zig-anything app record`: runs the original program on every input twice
//! and stores what it did as cases.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const case = @import("case.zig");
const normalize = @import("normalize.zig");
const pattern = @import("pattern.zig");
const runner = @import("runner.zig");
const traps = @import("traps.zig");
const effects = @import("effects.zig");
const appstate = @import("appstate.zig");

fn sameList(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

pub const Options = struct {
    out_dir: []const u8,
    inputs_path: []const u8,
    traps: bool = false,
    timeout_ms: u64 = 30_000,
    normalizers: []const normalize.Spec,
    env: []const []const u8 = &.{},
    command: []const []const u8,
    /// HTTP mode: the port the server listens on.
    http_port: ?u16 = null,
    /// Side effects to capture with local sinks.
    effects: []const effects.Kind = &.{},
    fresh: []const []const u8 = &.{},
    db_reset: ?[]const u8 = null,
    db_dump: ?[]const u8 = null,
    server_args: []const []const u8 = &.{},
    pace_ms: u64 = 0,
    float_tolerance: f64 = 0,
    float_files: []const [2][]const u8 = &.{},
    effect_env: []const []const u8 = &.{},
};

/// app.json for these options.
pub fn configOf(arena: Allocator, opts: Options, fingerprint: []const case.Fingerprint, http_port: ?u16) !case.AppConfig {
    return .{
        .command = opts.command,
        .fingerprint = fingerprint,
        .normalizers = opts.normalizers,
        .env = opts.env,
        .timeout_ms = opts.timeout_ms,
        .http_port = http_port,
        .effects = try effectNames(arena, opts.effects),
        .fresh = opts.fresh,
        .db_reset = opts.db_reset,
        .db_dump = opts.db_dump,
        .server_args = opts.server_args,
        .pace_ms = opts.pace_ms,
        .float_tolerance = opts.float_tolerance,
        .float_files = opts.float_files,
        .effect_env = opts.effect_env,
    };
}

/// Names of the effect kinds, for app.json.
pub fn effectNames(arena: Allocator, kinds: []const effects.Kind) ![]const []const u8 {
    const out = try arena.alloc([]const u8, kinds.len);
    for (kinds, out) |k, *o| o.* = @tagName(k);
    return out;
}

/// Starts the sinks for `kinds`, or returns null when there are none.
pub fn startSinks(io: Io, kinds: []const effects.Kind, log: *Io.Writer) !?*effects.Sinks {
    if (kinds.len == 0) return null;
    return effects.Sinks.start(io, kinds) catch |e| {
        try log.print("error: cannot start the effect sinks: {s}\n", .{@errorName(e)});
        return error.Reported;
    };
}

pub const Summary = struct {
    cases: usize = 0,
    flaky: usize = 0,
    timeouts: usize = 0,
    wildcards: usize = 0,
};

/// Canonical, normalized form of one output (or the raw bytes when binary).
pub const Canon = struct { binary: bool, text: []const u8 };

pub fn canonical(arena: Allocator, set: *const normalize.Set, bytes: []const u8, sandbox: []const u8) !Canon {
    if (pattern.isBinary(bytes)) return .{ .binary = true, .text = bytes };
    const c = try pattern.canon(arena, bytes);
    return .{ .binary = false, .text = try set.apply(arena, c, sandbox) };
}

/// Makes command arguments that name existing files absolute, because each
/// run happens in its own sandbox folder. Returns their hashes as well.
pub fn resolveCommand(arena: Allocator, io: Io, command: []const []const u8) !struct {
    argv: []const []const u8,
    fingerprint: []const case.Fingerprint,
} {
    const cwd = Io.Dir.cwd();
    var argv: std.ArrayList([]const u8) = .empty;
    var fps: std.ArrayList(case.Fingerprint) = .empty;
    for (command, 0..) |arg, i| {
        const looks_like_path = i > 0 or std.mem.indexOfScalar(u8, arg, '/') != null;
        if (looks_like_path and !std.fs.path.isAbsolute(arg)) {
            const st = cwd.statFile(io, arg, .{}) catch null;
            if (st != null and st.?.kind == .file) {
                const abs = try cwd.realPathFileAlloc(io, arg, arena);
                try argv.append(arena, abs);
                const data = try cwd.readFileAlloc(io, arg, arena, .limited(256 << 20));
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
                try fps.append(arena, .{
                    .path = arg,
                    .sha256 = try arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower)),
                });
                continue;
            }
        }
        try argv.append(arena, arg);
    }
    return .{ .argv = argv.items, .fingerprint = fps.items };
}

fn sameStatus(a: runner.Result, b: runner.Result) bool {
    if (a.timeout != b.timeout) return false;
    if ((a.exit == null) != (b.exit == null)) return false;
    if (a.exit) |x| if (x != b.exit.?) return false;
    const sa = a.signal orelse "";
    const sb = b.signal orelse "";
    return std.mem.eql(u8, sa, sb);
}

fn sameFileSet(a: []const runner.FileOut, b: []const runner.FileOut) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x.path, y.path)) return false;
    return true;
}

/// Pattern for one output from two runs. Sets `flaky` when binary outputs differ.
pub fn outputPattern(arena: Allocator, set: *const normalize.Set, r1: []const u8, sb1: []const u8, r2: []const u8, sb2: []const u8, flaky: *bool, wildcards: *usize) !Canon {
    const c1 = try canonical(arena, set, r1, sb1);
    const c2 = try canonical(arena, set, r2, sb2);
    if (c1.binary or c2.binary) {
        if (!std.mem.eql(u8, r1, r2)) flaky.* = true;
        return .{ .binary = true, .text = r1 };
    }
    const merged = try pattern.merge(arena, c1.text, c2.text);
    if (!std.mem.eql(u8, merged, c1.text)) wildcards.* += 1;
    return .{ .binary = false, .text = merged };
}

pub fn run(arena: Allocator, io: Io, parent_env: *const std.process.Environ.Map, opts: Options, log: *Io.Writer) !Summary {
    const cwd = Io.Dir.cwd();
    const resolved = try resolveCommand(arena, io, opts.command);

    const inputs_text = cwd.readFileAlloc(io, opts.inputs_path, arena, .limited(64 << 20)) catch |err| {
        try log.print("error: cannot read inputs file {s}: {s}\n", .{ opts.inputs_path, @errorName(err) });
        return error.Reported;
    };
    var inputs = try case.parseInputs(arena, inputs_text);
    if (opts.traps) inputs = try traps.expand(arena, inputs);
    if (inputs.len == 0) {
        try log.print("error: {s} has no inputs\n", .{opts.inputs_path});
        return error.Reported;
    }
    if (opts.http_port) |port| return @import("http.zig").recordHttp(arena, io, parent_env, opts, port, inputs, log);

    var set = try normalize.Set.init(arena, opts.normalizers);
    defer set.deinit(arena);

    const cases_path = try std.fs.path.join(arena, &.{ opts.out_dir, case.cases_dir });
    cwd.deleteTree(io, cases_path) catch {};
    try cwd.createDirPath(io, cases_path);
    var cases_dir = try cwd.openDir(io, cases_path, .{});
    defer cases_dir.close(io);

    var used: std.StringHashMapUnmanaged(void) = .empty;
    var summary: Summary = .{};
    const sinks = try startSinks(io, opts.effects, log);
    defer if (sinks) |s| s.stop();
    const sink_env: []const []const u8 = if (sinks) |s| try std.mem.concat(arena, []const u8, &.{ try s.env(arena), try appstate.effectEnv(arena, s, opts.effect_env) }) else &.{};
    const fresh = appstate.loadFresh(arena, io, opts.fresh) catch |e| {
        try log.print("error: --fresh: {s}\n", .{@errorName(e)});
        return error.Reported;
    };

    for (inputs, 0..) |in0, idx| {
        var in = in0;
        in.files = try appstate.mergeFiles(arena, fresh, in0.files);
        const raw_name = in.name orelse try std.fmt.allocPrint(arena, "c{d:0>4}", .{idx + 1});
        var name = try case.sanitizeName(arena, raw_name);
        var n: usize = 2;
        while (used.contains(name)) : (n += 1) {
            name = try std.fmt.allocPrint(arena, "{s}-{d}", .{ try case.sanitizeName(arena, raw_name), n });
        }
        try used.put(arena, name, {});

        const run_opts: runner.Options = .{
            .command = resolved.argv,
            .args = in.args,
            .env = try std.mem.concat(arena, []const u8, &.{ opts.env, in.env, sink_env }),
            .stdin = in.stdin,
            .files_in = in.files,
            .timeout_ms = opts.timeout_ms,
            .parent_env = parent_env,
        };
        const state_env = try std.mem.concat(arena, []const u8, &.{ opts.env, in.env });
        if (sinks) |s| _ = try s.take(arena);
        if (opts.db_reset) |cmd| _ = try appstate.shell(arena, io, parent_env, state_env, cmd, "--db-reset", log);
        const r1 = try runner.run(arena, io, run_opts);
        const e1: []const u8 = if (sinks) |s| try s.take(arena) else "";
        const d1: []const u8 = if (opts.db_dump) |cmd| try appstate.shell(arena, io, parent_env, state_env, cmd, "--db-dump", log) else "";
        if (opts.db_reset) |cmd| _ = try appstate.shell(arena, io, parent_env, state_env, cmd, "--db-reset", log);
        const r2 = try runner.run(arena, io, run_opts);
        const e2: []const u8 = if (sinks) |s| try s.take(arena) else "";
        const d2: []const u8 = if (opts.db_dump) |cmd| try appstate.shell(arena, io, parent_env, state_env, cmd, "--db-dump", log) else "";

        var c: case.Case = .{
            .name = name,
            .args = in.args,
            .env = in.env,
            .stdin = in.stdin != null,
            .exit = r1.exit,
            .signal = r1.signal,
            .timeout = r1.timeout,
            .flaky = !sameStatus(r1, r2) or !sameFileSet(r1.files, r2.files) or !sameList(r1.removed, r2.removed),
            .files_removed = r1.removed,
        };

        var files_in: std.ArrayList([]const u8) = .empty;
        for (in.files) |f| try files_in.append(arena, f[0]);
        c.files_in = files_in.items;

        const out = try outputPattern(arena, &set, r1.stdout, r1.sandbox, r2.stdout, r2.sandbox, &c.flaky, &summary.wildcards);
        const err = try outputPattern(arena, &set, r1.stderr, r1.sandbox, r2.stderr, r2.sandbox, &c.flaky, &summary.wildcards);
        c.stdout_binary = out.binary;
        c.stderr_binary = err.binary;

        try cases_dir.createDirPath(io, name);
        var dir = try cases_dir.openDir(io, name, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "stdout", .data = out.text });
        try dir.writeFile(io, .{ .sub_path = "stderr", .data = err.text });
        if (in.stdin) |s| try dir.writeFile(io, .{ .sub_path = "stdin", .data = s });
        if (sinks != null) {
            const ep = try outputPattern(arena, &set, e1, r1.sandbox, e2, r2.sandbox, &c.flaky, &summary.wildcards);
            try dir.writeFile(io, .{ .sub_path = "effects", .data = ep.text });
            c.effects = true;
        }
        if (opts.db_dump != null) {
            const dp = try outputPattern(arena, &set, d1, r1.sandbox, d2, r2.sandbox, &c.flaky, &summary.wildcards);
            try dir.writeFile(io, .{ .sub_path = "db", .data = dp.text });
            c.db = true;
        }
        for (in.files) |f| {
            const p = try std.fs.path.join(arena, &.{ "in", f[0] });
            if (std.fs.path.dirname(p)) |d| try dir.createDirPath(io, d);
            try dir.writeFile(io, .{ .sub_path = p, .data = f[1] });
        }

        var files_out: std.ArrayList([]const u8) = .empty;
        var files_bin: std.ArrayList([]const u8) = .empty;
        for (r1.files) |f| {
            // Second run's content for the same path, when there is one.
            var other: []const u8 = f.content;
            for (r2.files) |g| if (std.mem.eql(u8, g.path, f.path)) {
                other = g.content;
            };
            const fp = try outputPattern(arena, &set, f.content, r1.sandbox, other, r2.sandbox, &c.flaky, &summary.wildcards);
            try files_out.append(arena, f.path);
            if (fp.binary) try files_bin.append(arena, f.path);
            const p = try std.fs.path.join(arena, &.{ "out", f.path });
            if (std.fs.path.dirname(p)) |d| try dir.createDirPath(io, d);
            try dir.writeFile(io, .{ .sub_path = p, .data = fp.text });
        }
        c.files_out = files_out.items;
        c.files_binary = files_bin.items;

        try dir.writeFile(io, .{ .sub_path = "case.json", .data = try case.writeJson(arena, c) });

        summary.cases += 1;
        if (c.flaky) {
            summary.flaky += 1;
            try log.print("warning: case {s} is flaky (two runs disagree)\n", .{name});
        }
        if (c.timeout) summary.timeouts += 1;
    }

    const config = try configOf(arena, opts, resolved.fingerprint, null);
    const app_path = try std.fs.path.join(arena, &.{ opts.out_dir, "app.json" });
    try cwd.writeFile(io, .{ .sub_path = app_path, .data = try case.writeJson(arena, config) });
    return summary;
}
