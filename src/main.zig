const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const options = @import("build_options");

const normalize = @import("normalize.zig");
const record = @import("record.zig");
const replay = @import("replay.zig");
const case = @import("case.zig");
const unitcmd = @import("unitcmd.zig");
const quality = @import("quality.zig");
const agent = @import("agent.zig");
const tools = @import("tools.zig");
const mcp = @import("mcp.zig");
const frontdoor = @import("frontdoor.zig");
const package = @import("package.zig");
const tune = @import("tune.zig");
const portmap = @import("map.zig");
const profile = @import("profile.zig");

pub const version = options.version;

const usage =
    \\zig-anything — rewrite your app in Zig, and prove it still behaves the same.
    \\
    \\Usage (whole app):
    \\  zig-anything app record [options] -- <original command...>
    \\  zig-anything app replay [options] -- <command to check...>
    \\  zig-anything app front-door [--name N] [--no-check] -- <original command...>
    \\  zig-anything app front-door --library [--name N] a Zig package re-exporting every unit's port
    \\                                                  Zig program that forwards unported commands to the original
    \\  zig-anything app wire --commands NAME... | --routes "METHOD /path"... [--unit U]... [--skip-gate] [--no-check]
    \\                                                  mark subcommands as answered by Zig handlers;
    \\                                                  --unit lets the handlers @import a unit's port
    \\  zig-anything app lift                           standalone Zig program, once replay passes with 0% fallback
    \\  zig-anything app package [--platforms all] [--original SPEC] [--lifted]  npm package of the front door
    \\
    \\Usage (one unit = functions of one source file):
    \\  zig-anything profile [--top N] -- <command...>  where the time goes (Python, Node, Ruby) and what to port first
    \\  zig-anything analyze <file> [--lang L]          list portable functions and risks
    \\  zig-anything analyze <folder> [--write] [--json] port plan: pieces in dependency order
    \\  zig-anything bridge <file> [--fn F]... [--name N] [--batch FN:PARAM]... [--force]
    \\                                                  create unit.json, zig/<unit>/ and the wrapper
    \\  zig-anything refresh <unit> [--batch FN:PARAM]...
    \\                                                  regenerate bridge, runtime and wrapper; --batch adds batch classes
    \\  zig-anything record <unit> [--count N] [--seed S] [--inputs FILE]
    \\                    [--from-tests -- <test command>]   also record the calls the project's tests make
    \\                    [--pin-clock]                     fix time and random numbers (Python, JS)
    \\  zig-anything build <unit> [--optimize MODE] [--cpu C]
    \\  zig-anything diff <unit> [--float-tolerance X] [--ignore-key-order] [--messages] [--json]
    \\  zig-anything enable <unit> [--force]            route callers to the port (Python, JS, Ruby)
    \\  zig-anything disable <unit>
    \\  zig-anything shadow <unit> [--out FILE] [--log FILE]
    \\                                                  drop-in module: the original's results, the port checked on every call
    \\  zig-anything gate <unit> [--json]              fmt, no unsafe, implemented, API, tests, build, behavior, error paths
    \\  zig-anything fuzz <unit> [--cases N] [--seed S] [--time SECS] [--keep]
    \\  zig-anything bench <unit> [--min-ms N]          time original and port, bridge included
    \\  zig-anything tune <unit> [--goal speed|memory|size] [--apply]
    \\                    [--optimize A,B] [--cpu A,B] [--allocator smp,c,page] [--repeat N] [--noise PCT]
    \\                                                 build each setting, keep those that match, pick the best
    \\  zig-anything report <unit> [--out DIR]          REPORT.md and card.svg
    \\  zig-anything map [--write] [--check] [--json]   every port at a glance; --check fails on stale recordings
    \\  zig-anything clean [unit...] [--dry-run]       remove build outputs (ports rebuild them)
    \\  zig-anything package <unit> [--out DIR] [--name N] [--version V] [--cpu C]
    \\                                                  installable Python or npm package of the port
    \\
    \\Agents:
    \\  zig-anything go <file> [--fn F]... [--agent claude|codex|gemini|opencode | --agent-cmd CMD] [--rounds N]
    \\                                                  bridge, record, diff, gate, enable; TASK.md when the port needs work
    \\  zig-anything mcp                                MCP server on stdio (tools = these commands)
    \\  zig-anything setup [--agent A]... [--remove] [--dry-run]
    \\                                                  register the MCP server and skill with coding agents
    \\  zig-anything tools [--markdown]                 list the MCP tools
    \\  zig-anything doctor                             check toolchains
    \\
    \\  zig-anything help
    \\  zig-anything --version
    \\
    \\app record options:
    \\  --inputs FILE              inputs, one JSON object per line (default: <out>/inputs.jsonl)
    \\  --out DIR                  recording folder (default: zig-anything)
    \\  --traps                    add trap variants of every input (Unicode, numbers, empty, long)
    \\  --http PORT                HTTP mode: start the server (PORT=<port>) and send each input
    \\                             {"method","path","headers","body"} as a request
    \\  --effects smtp,http        also record the email (SMTP) and webhooks (HTTP) it sends,
    \\                             through local sinks given as SMTP_HOST/SMTP_PORT and WEBHOOK_URL
    \\  --timeout SECS             time limit per run (default: 30)
    \\  --normalize NAME[=REGEX]   add a normalizer (built-in: timestamp, uuid, epoch, hexaddr)
    \\  --no-default-normalizers   do not apply timestamp and uuid by default
    \\  --env KEY[=VALUE]          pass an environment variable to every run
    \\  --fresh PATH               a project file or folder every case starts from (snapshotted;
    \\                             changed and removed files are compared). Repeatable
    \\  --db-reset CMD             shell command run before each case (or server start)
    \\  --db-dump CMD              shell command whose output (the database state) is recorded
    \\                             after each case or request
    \\  --server-arg ARG           HTTP: an argument every server start gets. Repeatable
    \\  --pace MS                  HTTP: wait after each response (work done after answering)
    \\  --float-tolerance X        numbers in outputs match within X (relative; absolute below 1)
    \\  --float-file PATH=FMT      a written file of raw floats (f32le or f64le), compared value
    \\                             by value within --float-tolerance. Repeatable
    \\  --effect-env VAR=KIND      point an app setting at a sink: http-url, smtp-host, smtp-port
    \\                             or smtp-url (implies that effect). Repeatable
    \\
    \\app replay options:
    \\  --out DIR                  recording folder (default: zig-anything)
    \\  --case NAME                replay only this case (repeatable)
    \\  --timeout SECS             override the recorded time limit
    \\  --report FILE              Markdown report path (default: <out>/replay-report.md)
    \\  --json                     print the result as JSON on stdout
    \\  --port N                   HTTP: the port the build listens on (default: the recorded one)
    \\
    \\Exit codes: 0 all match, 1 mismatch, 2 usage error or no recording.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buf);
    const out = &stdout_fw.interface;
    var stderr_buf: [4096]u8 = undefined;
    var stderr_fw: Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buf);
    const err = &stderr_fw.interface;
    defer out.flush() catch {};
    defer err.flush() catch {};

    const code = dispatch(arena, io, init.environ_map, args[1..], out, err) catch |e| switch (e) {
        error.Usage => blk: {
            try err.writeAll("\n");
            try err.writeAll(usage);
            break :blk 2;
        },
        error.Reported, error.NoRecording => 2,
        else => return e,
    };
    return code;
}

pub fn dispatch(arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (args.len == 0) {
        try out.writeAll(usage);
        return 0;
    }
    const cmd = args[0];
    if (eql(cmd, "--version") or eql(cmd, "version")) {
        try out.print("zig-anything {s}\n", .{version});
        return 0;
    }
    if (eql(cmd, "help") or eql(cmd, "--help") or eql(cmd, "-h")) {
        try out.writeAll(usage);
        return 0;
    }
    const ctx: unitcmd.Ctx = .{ .arena = arena, .io = io, .env = env, .out = out, .err = err };
    const rest: []const []const u8 = @ptrCast(args[1..]);
    const unit_cmds = .{
        .{ "analyze", unitcmd.cmdAnalyze },
        .{ "bridge", unitcmd.cmdBridge },
        .{ "refresh", unitcmd.cmdRefresh },
        .{ "record", unitcmd.cmdRecord },
        .{ "build", unitcmd.cmdBuild },
        .{ "diff", unitcmd.cmdDiff },
        .{ "enable", unitcmd.cmdEnable },
        .{ "disable", unitcmd.cmdDisable },
        .{ "gate", quality.cmdGate },
        .{ "fuzz", quality.cmdFuzz },
        .{ "bench", quality.cmdBench },
        .{ "tune", tune.cmdTune },
        .{ "map", portmap.cmdMap },
        .{ "profile", profile.cmdProfile },
        .{ "clean", portmap.cmdClean },
        .{ "report", quality.cmdReport },
        .{ "go", agent.cmdGo },
        .{ "setup", agent.cmdSetup },
        .{ "doctor", agent.cmdDoctor },
        .{ "package", package.cmdPackage },
        .{ "shadow", unitcmd.cmdShadow },
    };
    if (eql(cmd, "mcp")) return mcp.serve(arena, io, env, version, dispatch);
    if (eql(cmd, "tools")) {
        if (args.len > 1 and eql(args[1], "--markdown")) {
            try tools.writeMarkdown(arena, out);
            return 0;
        }
        for (tools.all) |t| try out.print("{s:<16} {s}\n", .{ t.name, t.desc });
        return 0;
    }
    // --json for the commands without a JSON form of their own: their text
    // output, line by line, with the exit code.
    const text_cmds = [_][]const u8{ "shadow", "enable", "disable", "report", "clean", "setup", "go", "package", "refresh", "record", "build", "bridge", "doctor" };
    var json_rest: std.ArrayList([]const u8) = .empty;
    var wants_json = false;
    for (text_cmds) |t| if (eql(cmd, t)) {
        for (rest) |x| {
            if (eql(x, "--")) break;
            if (eql(x, "--json")) wants_json = true;
        }
    };
    if (wants_json) {
        var seen_dash = false;
        for (rest) |x| {
            if (eql(x, "--")) seen_dash = true;
            if (!seen_dash and eql(x, "--json")) continue;
            try json_rest.append(arena, x);
        }
        var captured: Io.Writer.Allocating = .init(arena);
        const jctx: unitcmd.Ctx = .{ .arena = arena, .io = io, .env = env, .out = &captured.writer, .err = err };
        var code: u8 = 0;
        inline for (unit_cmds) |uc| {
            if (eql(cmd, uc[0])) code = try uc[1](jctx, json_rest.items);
        }
        var lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, captured.written(), '\n');
        while (it.next()) |l| if (l.len > 0) try lines.append(arena, l);
        try std.json.Stringify.value(.{ .schema = try std.fmt.allocPrint(arena, "zig-anything/{s}@1", .{cmd}), .command = cmd, .exit = code, .lines = lines.items }, .{}, out);
        try out.writeByte('\n');
        return code;
    }
    inline for (unit_cmds) |uc| {
        if (eql(cmd, uc[0])) return uc[1](ctx, rest);
    }
    if (eql(cmd, "app")) {
        if (args.len < 2) {
            try err.writeAll("error: `app` needs a subcommand: record, replay, front-door, wire, lift or package\n");
            return error.Usage;
        }
        if (eql(args[1], "record")) return appRecord(arena, io, env, args[2..], out, err);
        if (eql(args[1], "replay")) return appReplay(arena, io, env, args[2..], out, err);
        const app_rest: []const []const u8 = @ptrCast(args[2..]);
        if (eql(args[1], "front-door")) return frontdoor.cmdFrontDoor(ctx, app_rest);
        if (eql(args[1], "wire")) return frontdoor.cmdWire(ctx, app_rest);
        if (eql(args[1], "lift")) return frontdoor.cmdLift(ctx, app_rest);
        if (eql(args[1], "package")) return @import("frontdoor_npm.zig").cmdAppPackage(ctx, app_rest);
        try err.print("error: unknown app subcommand: {s}\n", .{args[1]});
        return error.Usage;
    }
    try err.print("error: unknown command: {s}\n", .{cmd});
    return error.Usage;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Splits `opts... -- command...`.
fn splitCommand(args: []const [:0]const u8, err: *Io.Writer) !struct { opts: []const [:0]const u8, command: []const []const u8 } {
    for (args, 0..) |a, i| {
        if (eql(a, "--")) {
            if (i + 1 >= args.len) break;
            const cmd: []const [:0]const u8 = args[i + 1 ..];
            return .{ .opts = args[0..i], .command = @ptrCast(cmd) };
        }
    }
    try err.writeAll("error: give the command to run after `--`\n");
    return error.Usage;
}

fn value(opts: []const [:0]const u8, i: *usize, err: *Io.Writer) ![]const u8 {
    if (i.* + 1 >= opts.len) {
        try err.print("error: {s} needs a value\n", .{opts[i.*]});
        return error.Usage;
    }
    i.* += 1;
    return opts[i.*];
}

fn seconds(text: []const u8, err: *Io.Writer) !u64 {
    const s = std.fmt.parseInt(u64, text, 10) catch {
        try err.print("error: --timeout needs whole seconds, got {s}\n", .{text});
        return error.Usage;
    };
    if (s == 0 or s > 86_400) {
        try err.writeAll("error: --timeout must be between 1 and 86400\n");
        return error.Usage;
    }
    return s * 1000;
}

fn appRecord(arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    const split = try splitCommand(args, err);
    var o: record.Options = .{ .out_dir = "zig-anything", .inputs_path = "", .normalizers = &.{}, .command = split.command };
    var inputs: ?[]const u8 = null;
    var defaults = true;
    var extra: std.ArrayList(normalize.Spec) = .empty;
    var env_list: std.ArrayList([]const u8) = .empty;
    var fresh: std.ArrayList([]const u8) = .empty;
    var server_args: std.ArrayList([]const u8) = .empty;
    var float_files: std.ArrayList([2][]const u8) = .empty;
    var effect_env: std.ArrayList([]const u8) = .empty;
    var kinds: std.ArrayList(@import("effects.zig").Kind) = .empty;

    var i: usize = 0;
    while (i < split.opts.len) : (i += 1) {
        const a = split.opts[i];
        if (eql(a, "--fresh")) {
            try fresh.append(arena, try value(split.opts, &i, err));
        } else if (eql(a, "--db-reset")) {
            o.db_reset = try value(split.opts, &i, err);
        } else if (eql(a, "--db-dump")) {
            o.db_dump = try value(split.opts, &i, err);
        } else if (eql(a, "--server-arg")) {
            try server_args.append(arena, try value(split.opts, &i, err));
        } else if (eql(a, "--pace")) {
            const v = try value(split.opts, &i, err);
            o.pace_ms = std.fmt.parseInt(u64, v, 10) catch {
                try err.print("error: --pace needs milliseconds, got {s}\n", .{v});
                return error.Usage;
            };
        } else if (eql(a, "--float-tolerance")) {
            const v = try value(split.opts, &i, err);
            o.float_tolerance = std.fmt.parseFloat(f64, v) catch {
                try err.print("error: --float-tolerance needs a number, got {s}\n", .{v});
                return error.Usage;
            };
        } else if (eql(a, "--float-file")) {
            const v = try value(split.opts, &i, err);
            const eq = std.mem.lastIndexOfScalar(u8, v, '=') orelse 0;
            const fmt = if (eq > 0) v[eq + 1 ..] else "";
            if (!eql(fmt, "f32le") and !eql(fmt, "f64le")) {
                try err.print("error: --float-file takes PATH=f32le or PATH=f64le, got {s}\n", .{v});
                return error.Usage;
            }
            try float_files.append(arena, .{ v[0..eq], fmt });
        } else if (eql(a, "--effect-env")) {
            const v = try value(split.opts, &i, err);
            const k = @import("appstate.zig").effectEnvKind(v) orelse {
                try err.print("error: --effect-env takes VAR=http-url, VAR=smtp-host, VAR=smtp-port or VAR=smtp-url, got {s}\n", .{v});
                return error.Usage;
            };
            try effect_env.append(arena, v);
            try kinds.append(arena, k);
        } else if (eql(a, "--inputs")) {
            inputs = try value(split.opts, &i, err);
        } else if (eql(a, "--out")) {
            o.out_dir = try value(split.opts, &i, err);
        } else if (eql(a, "--traps")) {
            o.traps = true;
        } else if (eql(a, "--http")) {
            const v = try value(split.opts, &i, err);
            o.http_port = std.fmt.parseInt(u16, v, 10) catch {
                try err.print("error: --http needs a port number, got {s}\n", .{v});
                return error.Usage;
            };
        } else if (eql(a, "--effects")) {
            const v = try value(split.opts, &i, err);
            o.effects = @import("effects.zig").parseKinds(v) orelse {
                try err.print("error: --effects takes smtp, http or smtp,http, got {s}\n", .{v});
                return error.Usage;
            };
        } else if (eql(a, "--timeout")) {
            o.timeout_ms = try seconds(try value(split.opts, &i, err), err);
        } else if (eql(a, "--no-default-normalizers")) {
            defaults = false;
        } else if (eql(a, "--normalize")) {
            const spec_text = try value(split.opts, &i, err);
            const spec = normalize.parseSpec(spec_text) catch |e| {
                try err.print("error: bad --normalize {s}: {s} (names use a-z, 0-9, _ and -)\n", .{ spec_text, @errorName(e) });
                return error.Usage;
            };
            var re = @import("regex.zig").Regex.compile(arena, spec.regex) catch {
                try err.print("error: --normalize {s}: invalid regex\n", .{spec.name});
                return error.Usage;
            };
            re.deinit(arena);
            try extra.append(arena, spec);
        } else if (eql(a, "--env")) {
            const kv = try value(split.opts, &i, err);
            if (std.mem.indexOfScalar(u8, kv, '=') != null) {
                try env_list.append(arena, kv);
            } else if (env.get(kv)) |v| {
                try env_list.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ kv, v }));
            }
        } else {
            try err.print("error: unknown option for app record: {s}\n", .{a});
            return error.Usage;
        }
    }

    var specs: std.ArrayList(normalize.Spec) = .empty;
    if (defaults) for (normalize.builtins) |b| if (b.default_on) try specs.append(arena, b.spec);
    for (extra.items) |s| {
        var dup = false;
        for (specs.items) |have| if (eql(have.name, s.name)) {
            dup = true;
        };
        if (!dup) try specs.append(arena, s);
    }
    o.normalizers = specs.items;
    o.env = env_list.items;
    o.fresh = fresh.items;
    o.server_args = server_args.items;
    o.float_files = float_files.items;
    o.effect_env = effect_env.items;
    // --effect-env implies its effect kind.
    if (kinds.items.len > 0) {
        var all: std.ArrayList(@import("effects.zig").Kind) = .empty;
        try all.appendSlice(arena, o.effects);
        for (kinds.items) |k| if (std.mem.indexOfScalar(@import("effects.zig").Kind, all.items, k) == null) try all.append(arena, k);
        o.effects = all.items;
    }
    o.inputs_path = inputs orelse try std.fs.path.join(arena, &.{ o.out_dir, "inputs.jsonl" });

    const s = try record.run(arena, io, env, o, err);
    try out.print("recorded {d} cases in {s}/{s} ({d} with wildcards, {d} flaky, {d} timeouts)\n", .{
        s.cases, o.out_dir, case.cases_dir, s.wildcards, s.flaky, s.timeouts,
    });
    return 0;
}

fn appReplay(arena: Allocator, io: Io, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    const split = try splitCommand(args, err);
    var o: replay.Options = .{ .out_dir = "zig-anything", .command = split.command };
    var json = false;
    var only: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < split.opts.len) : (i += 1) {
        const a = split.opts[i];
        if (eql(a, "--out")) {
            o.out_dir = try value(split.opts, &i, err);
        } else if (eql(a, "--case")) {
            try only.append(arena, try value(split.opts, &i, err));
        } else if (eql(a, "--timeout")) {
            o.timeout_ms = try seconds(try value(split.opts, &i, err), err);
        } else if (eql(a, "--report")) {
            o.report_path = try value(split.opts, &i, err);
        } else if (eql(a, "--json")) {
            json = true;
        } else if (eql(a, "--port")) {
            const v = try value(split.opts, &i, err);
            o.port = std.fmt.parseInt(u16, v, 10) catch {
                try err.print("error: --port needs a port number, got {s}\n", .{v});
                return error.Usage;
            };
        } else {
            try err.print("error: unknown option for app replay: {s}\n", .{a});
            return error.Usage;
        }
    }
    o.only = only.items;

    const report = try replay.run(arena, io, env, o, err);
    if (report.total == 0) {
        try err.writeAll("error: no cases matched\n");
        return 2;
    }
    if (json) {
        try std.json.Stringify.value(report, .{}, out);
        try out.writeByte('\n');
    } else {
        for (report.cases) |c| {
            if (c.pass) continue;
            for (c.diffs) |d| {
                try out.print("FAIL {s}: {s}", .{ c.name, d.what });
                if (d.line > 0) try out.print(" line {d}", .{d.line});
                try out.print("\n  expected: {s}\n  actual:   {s}\n", .{ d.expected, d.actual });
            }
        }
        try out.print("{d}/{d} cases match ({d} failed)\n", .{ report.passed, report.total, report.failed });
    }
    return if (report.failed == 0) 0 else 1;
}

test {
    _ = @import("regex.zig");
    _ = @import("normalize.zig");
    _ = @import("pattern.zig");
    _ = @import("case.zig");
    _ = @import("traps.zig");
    _ = @import("record.zig");
    _ = @import("replay.zig");
    _ = @import("runner.zig");
    _ = @import("value.zig");
    _ = @import("gen.zig");
    _ = @import("runtime/zart.zig");
    _ = @import("unit.zig");
    _ = @import("scaffold.zig");
    _ = @import("lang.zig");
    _ = @import("unitcmd.zig");
    _ = @import("exec.zig");
    _ = @import("cdecl.zig");
    _ = @import("quality.zig");
    _ = @import("tune.zig");
    _ = @import("map.zig");
    _ = @import("profile.zig");
    _ = @import("effects.zig");
    _ = @import("appstate.zig");
    _ = @import("libmap.zig");
    _ = @import("fromtests.zig");
    _ = @import("plan.zig");
    _ = @import("tools.zig");
    _ = @import("mcp.zig");
    _ = @import("agent.zig");
    _ = @import("frontdoor.zig");
    _ = @import("frontdoor_npm.zig");
    _ = @import("http.zig");
    _ = @import("lang_go.zig");
    _ = @import("lang_java.zig");
    _ = @import("package.zig");
}
