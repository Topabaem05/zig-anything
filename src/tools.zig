//! One table describes every command. The MCP server (`zig-anything mcp`)
//! and docs/tools.md are generated from it, so they cannot drift apart.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Kind = enum { string, integer, number, boolean, strings };

pub const Param = struct {
    /// MCP name (snake_case). The CLI flag is the same with `-` for `_`.
    name: []const u8,
    kind: Kind,
    desc: []const u8,
    required: bool = false,
    /// Given as a positional CLI argument instead of a flag.
    positional: bool = false,
    /// The argv of the program to run, passed after `--`.
    command: bool = false,
};

pub const Tool = struct {
    name: []const u8,
    cli: []const []const u8,
    desc: []const u8,
    params: []const Param = &.{},
};

const unit_p: Param = .{ .name = "unit", .kind = .string, .required = true, .positional = true, .desc = "Unit name (or path to its unit.json)." };
const batch_p: Param = .{ .name = "batch", .kind = .string, .desc = "FUNCTION:PARAMETER (Python, JS, Ruby): add a batch class, e.g. SlugBatch(items).run(...), that keeps the items in Zig and runs the function over all of them per call, on all cores (JS through the Node-API addon; on wasm one thread). Python run_array and JS runArray return number results as one array. Replaces the unit's batches." };
const source_p: Param = .{ .name = "source", .kind = .string, .required = true, .positional = true, .desc = "Source file of the original (.py, .c, .js/.ts, .go, .rb, .java, .kt, .php, .cs, .ps1/.psm1)." };
const lang_p: Param = .{ .name = "lang", .kind = .string, .desc = "Language when the extension does not tell: python, c, js, go, ruby, java, kotlin, php." };
const fn_p: Param = .{ .name = "fn", .kind = .strings, .desc = "Only these functions (default: every portable one)." };

pub const all = [_]Tool{
    .{ .name = "analyze", .cli = &.{"analyze"}, .desc = "List the portable functions of a source file with parameter types, and risks (I/O, global state, nondeterminism) with file:line. Given a folder: a port plan for the whole repository: every source file analyzed, files that import each other grouped into pieces, pieces in dependency order.", .params = &.{
        .{ .name = "source", .kind = .string, .required = true, .positional = true, .desc = "A source file, or a folder for a port plan." },
        lang_p,
        .{ .name = "write", .kind = .boolean, .desc = "Folder: also save zig-anything/PLAN.md." },
        .{ .name = "json", .kind = .boolean, .desc = "Folder: print the plan as JSON." },
    } },
    .{ .name = "bridge", .cli = &.{"bridge"}, .desc = "Create a unit: zig-anything/units/<unit>/unit.json, the Zig port project zig/<unit>/ (port.zig stubs, generated bridge) and the caller-facing wrapper. Refuses a non-empty port folder unless force.", .params = &.{
        source_p,                                                                                                                                             fn_p,                                                                                                                                                                                                  lang_p,
        .{ .name = "name", .kind = .string, .desc = "Unit name (default: file stem)." },                                                                      .{ .name = "force", .kind = .boolean, .desc = "Regenerate the generated files; port.zig is kept." },                                                                                                   batch_p,
        .{ .name = "keep", .kind = .strings, .desc = "Functions to leave in the original language: NAME or \"NAME: reason\" (saved in unit.json as kept)." }, .{ .name = "as_json", .kind = .strings, .desc = "TS type parameters to bridge as JSON values (zart.Value), e.g. T, when the app only fills them with data; other generic functions are kept in JS." },
    } },
    .{ .name = "refresh", .cli = &.{"refresh"}, .desc = "Regenerate bridge.zig, zart.zig and the wrapper from unit.json (port.zig untouched).", .params = &.{ unit_p, batch_p } },
    .{ .name = "record", .cli = &.{"record"}, .desc = "Run the original on generated edge cases (and optional inputs) twice and save the outcomes to cases.jsonl. Cases that differ between the runs are marked flaky.", .params = &.{
        unit_p,
        .{ .name = "count", .kind = .integer, .desc = "Generated cases per function (default 200)." },
        .{ .name = "seed", .kind = .integer, .desc = "Generator seed (default 1)." },
        .{ .name = "inputs", .kind = .string, .desc = "Extra inputs: JSONL with {\"fn\": name, \"args\": [...]} per line, plus \"kwargs\": {...} for Python keyword arguments." },
        .{ .name = "pin_clock", .kind = .boolean, .desc = "Python and JS: fix the clock (2023-11-14T22:13:20Z) and random numbers (CPython seed(0), per call) for the original; the port reads the same values from zart.time(), zart.timeMs(), zart.random() and zart.randint(). Saved in unit.json." },
        .{ .name = "from_tests", .kind = .boolean, .desc = "Run the project's own test command (Python, Ruby, JS) with a tracer and add every distinct call of a ported function as an input." },
        .{ .name = "command", .kind = .strings, .command = true, .desc = "With from_tests: the test command, e.g. [\"python3\", \"-m\", \"pytest\"]." },
        .{ .name = "module", .kind = .string, .desc = "JS: import the original from this module (built output, e.g. dist/x.js) instead of the source; \"\" clears it. Saved in unit.json." },
        .{ .name = "resolve_from", .kind = .string, .desc = "JS: resolve npm packages from this folder's node_modules when the original's own lookup fails. Saved in unit.json." },
        .{ .name = "node_args", .kind = .string, .desc = "JS: extra node arguments for every driver run, space-separated. Saved in unit.json." },
    } },
    .{ .name = "build", .cli = &.{"build"}, .desc = "Build the Zig port (shared library, or wasm for JS units).", .params = &.{
        unit_p,
        .{ .name = "optimize", .kind = .string, .desc = "Debug, ReleaseSafe (default, or unit.json optimize), ReleaseFast or ReleaseSmall." },
        .{ .name = "cpu", .kind = .string, .desc = "CPU model: native (default, or unit.json cpu), baseline, x86_64_v3, apple_m1, ..." },
    } },
    .{ .name = "diff", .cli = &.{"diff"}, .desc = "Build the port and replay every recorded case through the wrapper callers use; list mismatches. Fails on a stale recording.", .params = &.{
        unit_p,
        .{ .name = "float_tolerance", .kind = .number, .desc = "Relative float tolerance (absolute below 1)." },
        .{ .name = "ignore_key_order", .kind = .boolean, .desc = "Compare objects without key order." },
        .{ .name = "messages", .kind = .boolean, .desc = "Compare error messages too (default: error types only)." },
        .{ .name = "json", .kind = .boolean, .desc = "Machine-readable result." },
        .{ .name = "max", .kind = .integer, .desc = "Mismatches to print (default 10)." },
    } },
    .{ .name = "gate", .cli = &.{"gate"}, .desc = "Check that a port is ready: fmt, no unsafe code or stubs in port.zig, every function present, port tests, ReleaseSafe build, fresh recording, all cases match, a recorded case for every error the port returns.", .params = &.{ unit_p, .{ .name = "json", .kind = .boolean, .desc = "Machine-readable result." } } },
    .{ .name = "fuzz", .cli = &.{"fuzz"}, .desc = "Compare original and port on fresh random inputs.", .params = &.{
        unit_p,
        .{ .name = "cases", .kind = .integer, .desc = "Cases per function per round (default 200)." },
        .{ .name = "seed", .kind = .integer, .desc = "Seed (default: random, printed)." },
        .{ .name = "time", .kind = .integer, .desc = "Keep going for this many seconds." },
        .{ .name = "keep", .kind = .boolean, .desc = "Append mismatching cases to the recording." },
        .{ .name = "json", .kind = .boolean, .desc = "Machine-readable result with every mismatch." },
    } },
    .{ .name = "bench", .cli = &.{"bench"}, .desc = "Time original and port per call, bridge included, and give a verdict. Also measures memory: allocations per call and peak native bytes of the port (za_stats), and the host heap (Python bytes, Ruby objects).", .params = &.{ unit_p, .{ .name = "min_ms", .kind = .integer, .desc = "Minimum time per function and side (default 200)." } } },
    .{ .name = "tune", .cli = &.{"tune"}, .desc = "Build the port with each optimize mode, CPU model (baseline, native, x86-64 levels, apple_m1, ...) and allocator (smp, c, page); keep the builds that still match the recording; time and measure each; pick the best for a goal. Ties within the noise go to the safest, most portable build.", .params = &.{
        unit_p,
        .{ .name = "goal", .kind = .string, .desc = "speed (default), memory or size." },
        .{ .name = "optimize", .kind = .string, .desc = "Comma list (default ReleaseSafe,ReleaseFast,ReleaseSmall)." },
        .{ .name = "cpu", .kind = .string, .desc = "Comma list of CPU models (default baseline,native, plus x86_64_v3 on AVX2 machines)." },
        .{ .name = "allocator", .kind = .string, .desc = "Comma list (default smp,c)." },
        .{ .name = "repeat", .kind = .integer, .desc = "Bench runs per build; the fastest counts (default 3)." },
        .{ .name = "noise", .kind = .integer, .desc = "Percent treated as a tie (default 5)." },
        .{ .name = "min_ms", .kind = .integer, .desc = "Minimum time per function and side (default 100)." },
        .{ .name = "apply", .kind = .boolean, .desc = "Save the pick to unit.json and leave the port built with it." },
    } },
    .{ .name = "profile", .cli = &.{"profile"}, .desc = "Run a real workload under the language's profiler (Python cProfile, Node --cpu-prof, a Ruby tracer). Lists the functions of this folder by inclusive time with their callers, marks the portable ones, picks the one to port first, says when to batch it, and flags time in compiled code or spent waiting, which a port does not shorten.", .params = &.{
        .{ .name = "command", .kind = .strings, .required = true, .command = true, .desc = "The workload, e.g. [\"python3\", \"bench.py\"]." },
        .{ .name = "top", .kind = .integer, .desc = "Functions to list (default 10)." },
    } },
    .{ .name = "map", .cli = &.{"map"}, .desc = "Show the whole port: every unit with its source, port, cases, last diff, gate and enable state; the app front door; source files not ported yet; units whose original changed since record.", .params = &.{
        .{ .name = "write", .kind = .boolean, .desc = "Also save zig/PORT_MAP.md." },
        .{ .name = "check", .kind = .boolean, .desc = "Exit 1 while any recording is stale (for CI)." },
        .{ .name = "json", .kind = .boolean, .desc = "Machine-readable result." },
    } },
    .{ .name = "clean", .cli = &.{"clean"}, .desc = "Remove build outputs of ports (zig-out, .zig-cache, driver binaries). Recordings, ports and wrappers stay.", .params = &.{
        .{ .name = "unit", .kind = .string, .positional = true, .desc = "One unit (default: all)." },
        .{ .name = "dry_run", .kind = .boolean, .desc = "Print what would be removed and its size." },
    } },
    .{ .name = "report", .cli = &.{"report"}, .desc = "Write REPORT.md and card.svg from the last diff, gate and bench.", .params = &.{ unit_p, .{ .name = "out", .kind = .string, .desc = "Output folder (default zig-anything/units/<unit>/report)." } } },
    .{ .name = "package", .cli = &.{"package"}, .desc = "Make an installable Python (pyproject) or npm package of a verified port: wrapper, built library (npm: the wasm module and Node-API addons), and for Python the original as the fallback.", .params = &.{
        unit_p,
        .{ .name = "out", .kind = .string, .desc = "Output folder (default dist/<unit>-zig)." },
        .{ .name = "name", .kind = .string, .desc = "Package name (default <unit>-zig)." },
        .{ .name = "version", .kind = .string, .desc = "Package version (default 0.1.0)." },
        .{ .name = "cpu", .kind = .string, .desc = "CPU model for the library (default: unit.json cpu, else baseline so it runs on any CPU of the arch)." },
        .{ .name = "napi", .kind = .string, .desc = "JS: Node-API addons to include, in napi/<platform>-<arch>/: host (default), all, none, or a comma list of darwin-arm64, darwin-x64, linux-x64, linux-arm64 (cross-built). Other platforms use the wasm module." },
        .{ .name = "force", .kind = .boolean, .desc = "Package even without a passing diff." },
        .{ .name = "dry_run", .kind = .boolean, .desc = "List the files the package would have; write and build nothing." },
    } },
    .{ .name = "enable", .cli = &.{"enable"}, .desc = "Route callers of the original (Python, JS, Ruby) to the port with one marked block; refuses until the last diff passed.", .params = &.{ unit_p, .{ .name = "force", .kind = .boolean, .desc = "Enable even without a passing diff." } } },
    .{ .name = "disable", .cli = &.{"disable"}, .desc = "Remove exactly the block that enable added.", .params = &.{unit_p} },
    .{ .name = "shadow", .cli = &.{"shadow"}, .desc = "Write a drop-in shadow module (Python, JS, Ruby, Go, Java/Kotlin, C): callers get the original's results, the port runs on every call too, and mismatches go to a log. Import it where the code imported the original.", .params = &.{
        unit_p,
        .{ .name = "out", .kind = .string, .desc = "Module path (default: next to the wrapper, <unit>_shadow.py / <unit>.shadow.mjs / <unit>_shadow.rb)." },
        .{ .name = "log", .kind = .string, .desc = "Shadow log (default zig-anything/units/<unit>/shadow.log; ZIG_ANYTHING_SHADOW_LOG overrides it at run time)." },
    } },
    .{ .name = "go", .cli = &.{"go"}, .desc = "Run the whole loop for a source file: bridge, record, diff, and gate + enable once the port matches. Stops at waiting_for_port with TASK.md when the port still needs work.", .params = &.{
        source_p,                                                   fn_p,                                                                   lang_p,
        .{ .name = "name", .kind = .string, .desc = "Unit name." }, .{ .name = "no_enable", .kind = .boolean, .desc = "Stop after gate." },
    } },
    .{ .name = "app_record", .cli = &.{ "app", "record" }, .desc = "Whole-app mode: run a CLI program on every input twice in a sandbox and record stdout, stderr, exit status and written files (and with effects, the email and webhooks it sends).", .params = &.{
        .{ .name = "command", .kind = .strings, .required = true, .command = true, .desc = "The original program and its fixed arguments, e.g. [\"python3\", \"app.py\"]." },
        .{ .name = "inputs", .kind = .string, .desc = "inputs.jsonl (default <out>/inputs.jsonl)." },
        .{ .name = "out", .kind = .string, .desc = "Recording folder (default zig-anything)." },
        .{ .name = "traps", .kind = .boolean, .desc = "Add trap variants of every input." },
        .{ .name = "http", .kind = .integer, .desc = "HTTP mode: the server's port; inputs are requests {method, path, headers, body}." },
        .{ .name = "effects", .kind = .string, .desc = "smtp, http or smtp,http: run local sinks (SMTP_HOST/SMTP_PORT, WEBHOOK_URL) and record what the program sends; replay compares it." },
        .{ .name = "timeout", .kind = .integer, .desc = "Seconds per run (default 30)." },
        .{ .name = "normalize", .kind = .strings, .desc = "Normalizers: built-in names or name=regex." },
        .{ .name = "env", .kind = .strings, .desc = "Environment for every run: KEY or KEY=VALUE." },
        .{ .name = "fresh", .kind = .strings, .desc = "Project files or folders every case (or server start) begins with; snapshotted, and changed and removed files are compared." },
        .{ .name = "db_reset", .kind = .string, .desc = "Shell command run in the project root before each case or server start, e.g. resetting a database." },
        .{ .name = "db_dump", .kind = .string, .desc = "Shell command whose output (the database state) is recorded after each case or request and compared on replay, e.g. sqlite3 app.db .dump." },
        .{ .name = "server_arg", .kind = .strings, .desc = "HTTP mode: arguments every server start gets after its command (the original and each build)." },
        .{ .name = "pace", .kind = .integer, .desc = "HTTP mode: milliseconds to wait after each response, for work the server does after answering." },
        .{ .name = "float_tolerance", .kind = .number, .desc = "Numbers in outputs match within this relative tolerance (absolute below 1), e.g. 1e-9." },
        .{ .name = "float_file", .kind = .strings, .desc = "Written files of raw floats compared value by value within float_tolerance: PATH=f32le or PATH=f64le." },
        .{ .name = "effect_env", .kind = .strings, .desc = "Point an app setting at a sink: VAR=http-url, VAR=smtp-host, VAR=smtp-port or VAR=smtp-url (implies that effect)." },
    } },
    .{ .name = "app_replay", .cli = &.{ "app", "replay" }, .desc = "Whole-app mode: run every recorded case against another build and report mismatches.", .params = &.{
        .{ .name = "command", .kind = .strings, .required = true, .command = true, .desc = "The program to check, e.g. [\"./zig-out/bin/app\"]." },
        .{ .name = "out", .kind = .string, .desc = "Recording folder (default zig-anything)." },
        .{ .name = "case", .kind = .strings, .desc = "Only these cases." },
        .{ .name = "timeout", .kind = .integer, .desc = "Seconds per run." },
        .{ .name = "json", .kind = .boolean, .desc = "Machine-readable result." },
        .{ .name = "port", .kind = .integer, .desc = "HTTP mode: the port the build listens on (default: the recorded one)." },
    } },
    .{ .name = "app_front_door", .cli = &.{ "app", "front-door" }, .desc = "Whole-app mode: create a Zig program that forwards every command to the original (100% fallback), as the start of a step-by-step port.", .params = &.{
        .{ .name = "command", .kind = .strings, .required = true, .command = true, .desc = "The original program and its fixed arguments." },
        .{ .name = "out", .kind = .string, .desc = "Recording folder (default zig-anything)." },
        .{ .name = "name", .kind = .string, .desc = "Program name (default app)." },
        .{ .name = "no_check", .kind = .boolean, .desc = "Only write the files; skip the build and the replay through the front door." },
        .{ .name = "library", .kind = .boolean, .desc = "A library (no command): zig/<name>/ is a Zig package that re-exports every unit's port; command is not needed." },
    } },
    .{ .name = "app_wire", .cli = &.{ "app", "wire" }, .desc = "Whole-app mode: mark subcommands as answered by Zig handlers in the front door.", .params = &.{
        .{ .name = "commands", .kind = .strings, .desc = "First arguments (subcommands) that the Zig front door now answers." },
        .{ .name = "out", .kind = .string, .desc = "Recording folder (default zig-anything)." },
        .{ .name = "routes", .kind = .strings, .desc = "HTTP front door: routes the Zig handlers now answer, \"METHOD /path\" (path without the query)." },
        .{ .name = "unit", .kind = .strings, .desc = "Units whose port.zig the handlers may @import (\"<unit>\"); each must pass gate first." },
        .{ .name = "skip_gate", .kind = .boolean, .desc = "Wire the units without running their gate." },
        .{ .name = "no_check", .kind = .boolean, .desc = "Skip the build and the replay through the front door." },
    } },
    .{ .name = "app_lift", .cli = &.{ "app", "lift" }, .desc = "Whole-app mode: copy the front door to a standalone Zig program without the fallback; refuses until replay passes with 0% fallback.", .params = &.{.{ .name = "out", .kind = .string, .desc = "Recording folder (default zig-anything)." }} },
    .{ .name = "app_package", .cli = &.{ "app", "package" }, .desc = "Whole-app mode: an npm package of the CLI front door (or of the lifted program): a JS shim as the command, the front door built per platform in native/, and the original as the fallback (its files, or an npm package it carries). Needs the replay to pass (or force).", .params = &.{
        .{ .name = "bin", .kind = .string, .desc = "Command name (default: the front door's name)." },
        .{ .name = "name", .kind = .string, .desc = "npm package name (default <bin>-zig)." },
        .{ .name = "version", .kind = .string, .desc = "Package version (default 0.1.0)." },
        .{ .name = "out", .kind = .string, .desc = "Output folder (default dist/<name>)." },
        .{ .name = "platforms", .kind = .string, .desc = "host (default), all, none, or a list of darwin-arm64, darwin-x64, linux-x64, linux-arm64, win32-x64, win32-arm64." },
        .{ .name = "original", .kind = .string, .desc = "The original is this npm package (an npm pack spec: name@range, folder, tarball); it is unpacked into the package and its dependencies become the package's. Without it the original's files are copied in." },
        .{ .name = "include", .kind = .strings, .desc = "More files or folders of the original to copy in (relative to this folder)." },
        .{ .name = "lifted", .kind = .boolean, .desc = "Package the lifted program (app lift) instead: no fallback." },
        .{ .name = "no_fallback", .kind = .boolean, .desc = "Ship no original: commands without a handler fail with exit code 70." },
        .{ .name = "force", .kind = .boolean, .desc = "Package without replaying the recording first." },
        .{ .name = "dry_run", .kind = .boolean, .desc = "List the files it would write; build and write nothing." },
    } },
    .{ .name = "doctor", .cli = &.{"doctor"}, .desc = "Show which toolchains are available (zig, python3, node, go, ruby, java, kotlinc, php)." },
};

pub fn flagName(arena: Allocator, name: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, name);
    for (out) |*c| if (c.* == '_') {
        c.* = '-';
    };
    return out;
}

/// Turns MCP arguments into CLI arguments for `tool`.
pub fn toArgv(arena: Allocator, tool: Tool, args: ?std.json.Value) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, tool.cli);
    var command: ?[]const std.json.Value = null;
    const obj = if (args) |a| (if (a == .object) a.object else null) else null;
    for (tool.params) |p| {
        const v = if (obj) |o| o.get(p.name) else null;
        if (v == null or v.? == .null) {
            if (p.required) return error.MissingArgument;
            continue;
        }
        const val = v.?;
        if (p.command) {
            if (val != .array) return error.BadArgument;
            command = val.array.items;
            continue;
        }
        const flag = try std.fmt.allocPrint(arena, "--{s}", .{try flagName(arena, p.name)});
        switch (p.kind) {
            .boolean => {
                if (val != .bool) return error.BadArgument;
                if (val.bool) try argv.append(arena, flag);
            },
            .strings => {
                const items: []const std.json.Value = if (val == .array) val.array.items else &.{val};
                for (items) |it| {
                    if (it != .string) return error.BadArgument;
                    if (!p.positional) try argv.append(arena, flag);
                    try argv.append(arena, it.string);
                }
            },
            else => {
                const s = switch (val) {
                    .string => |x| x,
                    .integer => |x| try std.fmt.allocPrint(arena, "{d}", .{x}),
                    .float => |x| try std.fmt.allocPrint(arena, "{d}", .{x}),
                    else => return error.BadArgument,
                };
                if (!p.positional) try argv.append(arena, flag);
                try argv.append(arena, s);
            },
        }
    }
    if (command) |c| {
        try argv.append(arena, "--");
        for (c) |it| {
            if (it != .string) return error.BadArgument;
            try argv.append(arena, it.string);
        }
    }
    return argv.items;
}

/// JSON Schema of a tool's arguments.
pub fn writeSchema(w: *Io.Writer, tool: Tool) !void {
    try w.writeAll("{\"type\":\"object\",\"properties\":{");
    for (tool.params, 0..) |p, i| {
        if (i > 0) try w.writeByte(',');
        try std.json.Stringify.encodeJsonString(p.name, .{}, w);
        try w.writeAll(":{");
        switch (p.kind) {
            .strings => try w.writeAll("\"type\":\"array\",\"items\":{\"type\":\"string\"}"),
            else => try w.print("\"type\":\"{s}\"", .{@tagName(p.kind)}),
        }
        try w.writeAll(",\"description\":");
        try std.json.Stringify.encodeJsonString(p.desc, .{}, w);
        try w.writeByte('}');
    }
    try w.writeAll("},\"required\":[");
    var n: usize = 0;
    for (tool.params) |p| if (p.required) {
        if (n > 0) try w.writeByte(',');
        try std.json.Stringify.encodeJsonString(p.name, .{}, w);
        n += 1;
    };
    try w.writeAll("]}");
}

/// docs/tools.md
pub fn writeMarkdown(arena: Allocator, w: *Io.Writer) !void {
    try w.writeAll(
        \\# Tools
        \\
        \\Every command is available on the command line and as an MCP tool
        \\(`zig-anything mcp`, stdio). This file is generated by
        \\`zig-anything tools --markdown`; CI checks that it is current.
        \\
        \\
    );
    for (all) |t| {
        try w.print("## `{s}`\n\nCLI: `zig-anything", .{t.name});
        for (t.cli) |c| try w.print(" {s}", .{c});
        for (t.params) |p| {
            if (p.positional) try w.print(" <{s}>", .{p.name});
        }
        for (t.params) |p| {
            if (p.positional or p.command) continue;
            try w.print(" [--{s}{s}]", .{ try flagName(arena, p.name), if (p.kind == .boolean) "" else " …" });
        }
        for (t.params) |p| if (p.command) try w.writeAll(" -- <command…>");
        try w.print("`\n\n{s}\n\n", .{t.desc});
        if (t.params.len == 0) continue;
        try w.writeAll("| Argument | Type | Required | Description |\n|---|---|---|---|\n");
        for (t.params) |p| {
            const ty = switch (p.kind) {
                .strings => "string[]",
                else => @tagName(p.kind),
            };
            try w.print("| `{s}` | {s} | {s} | {s} |\n", .{ p.name, ty, if (p.required) "yes" else "", p.desc });
        }
        try w.writeByte('\n');
    }
}

fn byName(name: []const u8) Tool {
    for (all) |t| if (std.mem.eql(u8, t.name, name)) return t;
    unreachable;
}

test "MCP arguments become CLI arguments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"unit":"colorsys","float_tolerance":1e-9,"ignore_key_order":true,"messages":false}
    , .{});
    const argv = try toArgv(a, byName("diff"), args);
    const want = [_][]const u8{ "diff", "colorsys", "--float-tolerance", "0.000000001", "--ignore-key-order" };
    try std.testing.expectEqual(want.len, argv.len);
    for (want, argv) |x, y| try std.testing.expectEqualStrings(x, y);

    const rec = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"command":["python3","app.py"],"traps":true,"normalize":["uuid","pid=pid \\d+"]}
    , .{});
    const argv2 = try toArgv(a, byName("app_record"), rec);
    const want2 = [_][]const u8{ "app", "record", "--traps", "--normalize", "uuid", "--normalize", "pid=pid \\d+", "--", "python3", "app.py" };
    try std.testing.expectEqual(want2.len, argv2.len);
    for (want2, argv2) |x, y| try std.testing.expectEqualStrings(x, y);
    try std.testing.expectError(error.MissingArgument, toArgv(a, byName("diff"), null));
}
