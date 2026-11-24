//! Agent integration: `go` (the whole loop), `setup` (register the MCP
//! server and the skill with coding agents) and `doctor`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const exec = @import("exec.zig");
const lang_mod = @import("lang.zig");
const quality = @import("quality.zig");
const unit_mod = @import("unit.zig");
const unitcmd = @import("unitcmd.zig");
const Ctx = unitcmd.Ctx;

pub const skill = @embedFile("skill/SKILL.md");

// ------------------------------------------------------------ go

const State = enum { bridged, recorded, waiting_for_port, gate_failed, gated, enabled };

fn writeState(ctx: Ctx, p: unit_mod.Paths, unit: []const u8, state: State, round: usize, detail: []const u8) !void {
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(.{ .schema = "zig-anything/state@1", .unit = unit, .state = @tagName(state), .round = round, .detail = detail }, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.writeByte('\n');
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try std.fs.path.join(ctx.arena, &.{ p.dir, "state.json" }), .data = aw.written() });
}

fn writeTask(ctx: Ctx, u: unit_mod.Unit, p: unit_mod.Paths, headline: []const u8, details: []const u8) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    const w = &aw.writer;
    try w.print(
        \\# Port task: unit `{[n]s}`
        \\
        \\Original: `{[s]s}` ({[l]s}). Port: `{[d]s}/src/port.zig`.
        \\
        \\Status: {[h]s}
        \\
        \\## Rules
        \\
        \\* Edit only `{[d]s}/src/port.zig` (you may add `test` blocks there).
        \\  Do not edit the original, the recording, `bridge.zig` or `zart.zig`.
        \\* Reproduce the original exactly, including edge cases: NaN, infinities,
        \\  -0, empty inputs, Unicode, integer vs float results, error types.
        \\* Raise the original's exception by returning an error with the same name
        \\  (`error.ValueError`); set its text with `zart.message(...)`.
        \\* No `@ptrCast`, `@intFromPtr`, `unreachable` or `@panic` in port.zig.
        \\* Check your work: `zig-anything diff {[n]s}`; when it passes,
        \\  `zig-anything gate {[n]s}`.
        \\
        \\## Functions
        \\
        \\
    , .{ .n = u.name, .s = u.source, .l = u.lang, .d = u.port_dir, .h = headline });
    for (u.functions) |f| {
        try w.print("* `{s}(", .{f.name});
        for (f.params, 0..) |prm, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{s}: {s}", .{ prm.name, prm.type });
        }
        try w.print(") -> {s}`", .{f.returns});
        if (f.line > 0) try w.print(" ({s}:{d})", .{ u.source, f.line });
        try w.writeByte('\n');
    }
    try w.print("\n## Details\n\n{s}\n", .{details});
    const path = try std.fs.path.join(ctx.arena, &.{ p.dir, "TASK.md" });
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = aw.written() });
    return path;
}

fn agentArgv(ctx: Ctx, a: unitcmd.Args, task_path: []const u8, port_path: []const u8) !?[]const []const u8 {
    const prompt = try std.fmt.allocPrint(ctx.arena, "Read {s} and do what it says. Edit only {s}. Stop when `zig-anything diff` and `zig-anything gate` pass for the unit.", .{ task_path, port_path });
    if (a.get("agent-cmd")) |cmd| {
        var list: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, cmd, ' ');
        while (it.next()) |part| {
            const s1 = try std.mem.replaceOwned(u8, ctx.arena, part, "{task}", task_path);
            try list.append(ctx.arena, try std.mem.replaceOwned(u8, ctx.arena, s1, "{port}", port_path));
        }
        return list.items;
    }
    const agent = a.get("agent") orelse return null;
    const argv: []const []const u8 = if (std.mem.eql(u8, agent, "claude"))
        &.{ "claude", "-p", prompt, "--permission-mode", "acceptEdits" }
    else if (std.mem.eql(u8, agent, "codex"))
        &.{ "codex", "exec", "--full-auto", prompt }
    else if (std.mem.eql(u8, agent, "gemini"))
        &.{ "gemini", "--yolo", "-p", prompt }
    else if (std.mem.eql(u8, agent, "opencode"))
        &.{ "opencode", "run", prompt }
    else {
        try ctx.err.print("error: unknown --agent {s} (claude, codex, gemini, opencode; or --agent-cmd)\n", .{agent});
        return error.Usage;
    };
    return try ctx.arena.dupe([]const u8, argv);
}

pub fn cmdGo(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try unitcmd.parseArgs(ctx, args, &.{ "fn", "name", "lang", "agent", "agent-cmd", "rounds", "count", "inputs" }, &.{"no-enable"});
    if (a.positional.len != 1) {
        try ctx.err.writeAll("error: give one source file: zig-anything go <file> [--agent A]\n");
        return error.Usage;
    }
    const source = a.positional[0];
    const name = try unit_mod.sanitizeName(ctx.arena, a.get("name") orelse std.fs.path.stem(source));
    const p = try unit_mod.paths(ctx.arena, name);
    const cwd = Io.Dir.cwd();

    // 1. bridge
    if (cwd.statFile(ctx.io, p.unit_json, .{})) |_| {} else |_| {
        var bargs: std.ArrayList([]const u8) = .empty;
        try bargs.append(ctx.arena, source);
        for (a.all("fn")) |f| try bargs.appendSlice(ctx.arena, &.{ "--fn", f });
        if (a.get("lang")) |l| try bargs.appendSlice(ctx.arena, &.{ "--lang", l });
        try bargs.appendSlice(ctx.arena, &.{ "--name", name });
        if (try unitcmd.cmdBridge(ctx, bargs.items) != 0) return 1;
        try writeState(ctx, p, name, .bridged, 0, "");
    }
    var lu = try unitcmd.loadUnit(ctx, name);

    // 2. record when needed
    if (try unitcmd.staleness(ctx, lu.unit) != .fresh) {
        var rargs: std.ArrayList([]const u8) = .empty;
        try rargs.append(ctx.arena, name);
        if (a.get("count")) |c| try rargs.appendSlice(ctx.arena, &.{ "--count", c });
        if (a.get("inputs")) |i| try rargs.appendSlice(ctx.arena, &.{ "--inputs", i });
        if (try unitcmd.cmdRecord(ctx, rargs.items) != 0) return 1;
        try writeState(ctx, p, name, .recorded, 0, "");
        lu = try unitcmd.loadUnit(ctx, name);
    }
    const u = lu.unit;
    const port_path = try std.fs.path.join(ctx.arena, &.{ u.port_dir, "src", "port.zig" });
    const rounds = try a.int(usize, "rounds", 3);

    var round: usize = 0;
    while (true) : (round += 1) {
        // 3. build + diff
        var headline: []const u8 = "";
        var details: Io.Writer.Allocating = .init(ctx.arena);
        var ok = false;
        var state: State = .waiting_for_port;
        if (try unitcmd.buildPort(ctx, u, lu.lang, unitcmd.optimizeFor(u, "ReleaseSafe"))) {
            const cases = try unit_mod.readCases(ctx.arena, ctx.io, lu.paths.cases);
            const res = try unitcmd.diffCases(ctx, u, lu.lang, lu.paths.unit_json, cases, try unitcmd.compareOptions(u, a));
            try unitcmd.writeDiffJson(ctx, u, lu.paths.diff, res);
            try ctx.out.print("round {d}: {d}/{d} cases match\n", .{ round, res.passed, res.total });
            if (res.mismatches.len == 0 and res.total > 0) {
                // 4. gate
                var gate_out: Io.Writer.Allocating = .init(ctx.arena);
                var gctx = ctx;
                gctx.out = &gate_out.writer;
                const g = try quality.cmdGate(gctx, &.{name});
                try ctx.out.writeAll(gate_out.written());
                if (g == 0) {
                    ok = true;
                } else {
                    state = .gate_failed;
                    headline = "every recorded case matches, but `zig-anything gate` fails.";
                    try details.writer.print("Gate output:\n\n```\n{s}```\n", .{gate_out.written()});
                }
            } else {
                headline = try std.fmt.allocPrint(ctx.arena, "{d}/{d} recorded cases match.", .{ res.passed, res.total });
                try details.writer.writeAll("First mismatches (call: expected / actual):\n\n");
                for (res.mismatches[0..@min(15, res.mismatches.len)]) |m| {
                    try details.writer.print("* `{s}({s})`\n  * original: `{s}`\n  * port: `{s}`\n", .{ m.func, std.mem.trim(u8, m.args, "[]"), m.expected, m.actual });
                }
                if (res.mismatches.len > 15) try details.writer.print("\n…and {d} more in `{s}`.\n", .{ res.mismatches.len - 15, lu.paths.diff });
            }
        } else {
            headline = "the port does not build.";
            try details.writer.print("Run `zig-anything build {s}` to see the compiler errors.\n", .{name});
        }

        if (ok) break;
        const task = try writeTask(ctx, u, lu.paths, headline, details.written());
        try writeState(ctx, p, name, state, round, headline);
        const argv = try agentArgv(ctx, a, task, port_path) orelse {
            try ctx.out.print("status: {s}\nnext: edit {s} as described in {s}, then run `zig-anything go {s}` again\n", .{ @tagName(state), port_path, task, source });
            return 3;
        };
        if (round >= rounds) {
            try ctx.out.print("status: {s} after {d} agent rounds (see {s})\n", .{ @tagName(state), rounds, task });
            return 3;
        }
        try ctx.out.print("round {d}: running {s} on {s}\n", .{ round, argv[0], task });
        const r = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = argv }) catch |e| switch (e) {
            error.CommandNotFound => {
                try ctx.err.print("error: cannot run {s}\n", .{argv[0]});
                return 2;
            },
            else => return e,
        };
        if (!r.ok()) try ctx.err.print("warning: the agent exited with {any}\n{s}\n", .{ r.term, r.stderr[0..@min(2000, r.stderr.len)] });
    }

    // 5. enable
    try writeState(ctx, p, name, .gated, round, "");
    if (!a.has("no-enable") and lang_mod.supportsEnable(lu.lang)) {
        const already = try lang_mod.isEnabled(ctx.arena, ctx.io, lu.lang, u);
        if (!already) _ = try unitcmd.cmdEnable(ctx, &.{name});
        try writeState(ctx, p, name, .enabled, round, "");
        try ctx.out.print("status: enabled\n", .{});
    } else {
        try ctx.out.print("status: gated (port matches and passes the gate; link {s})\n", .{u.wrapper});
    }
    return 0;
}

// ------------------------------------------------------------ setup

const Agent = enum { claude, codex, cursor, gemini, opencode };

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn dirExists(io: Io, path: []const u8) bool {
    var d = Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

const Change = struct { path: []const u8, action: []const u8 };

/// Sets (or removes) `obj[key1][key2]` in a JSON config file; keeps
/// everything else, including key order. Writes a backup first.
fn editJson(ctx: Ctx, path: []const u8, outer: []const u8, entry: ?std.json.Value, dry: bool, changes: *std.ArrayList(Change)) !void {
    const cwd = Io.Dir.cwd();
    const old = cwd.readFileAlloc(ctx.io, path, ctx.arena, .limited(64 << 20)) catch null;
    var root: std.json.Value = if (old) |text| (std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{}) catch {
        try ctx.err.print("warning: {s} is not plain JSON (comments?); add the zig-anything entry by hand\n", .{path});
        return;
    }) else .{ .object = .empty };
    if (root != .object) {
        try ctx.err.print("warning: {s} is not a JSON object; skipped\n", .{path});
        return;
    }
    const gop = try root.object.getOrPut(ctx.arena, outer);
    if (!gop.found_existing) gop.value_ptr.* = .{ .object = .empty };
    if (gop.value_ptr.* != .object) {
        try ctx.err.print("warning: {s}: \"{s}\" is not an object; skipped\n", .{ path, outer });
        return;
    }
    var action: []const u8 = undefined;
    if (entry) |e| {
        try gop.value_ptr.object.put(ctx.arena, "zig-anything", e);
        action = "set zig-anything MCP server";
    } else {
        if (!gop.value_ptr.object.orderedRemove("zig-anything")) return;
        action = "removed zig-anything MCP server";
    }
    try changes.append(ctx.arena, .{ .path = path, .action = action });
    if (dry) return;
    if (old) |text| if (!no_backup) try cwd.writeFile(ctx.io, .{ .sub_path = try std.fmt.allocPrint(ctx.arena, "{s}.zig-anything.bak", .{path}), .data = text });
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(root, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.writeByte('\n');
    if (std.fs.path.dirname(path)) |d| try cwd.createDirPath(ctx.io, d);
    try cwd.writeFile(ctx.io, .{ .sub_path = path, .data = aw.written() });
}

fn editToml(ctx: Ctx, path: []const u8, exe: []const u8, remove: bool, dry: bool, changes: *std.ArrayList(Change)) !void {
    const cwd = Io.Dir.cwd();
    const start = "# >>> zig-anything >>>";
    const end = "# <<< zig-anything <<<";
    const old = cwd.readFileAlloc(ctx.io, path, ctx.arena, .limited(64 << 20)) catch "";
    var base: []const u8 = old;
    if (std.mem.indexOf(u8, old, start)) |s| {
        const e = std.mem.indexOf(u8, old[s..], end) orelse return;
        var stop = s + e + end.len;
        if (stop < old.len and old[stop] == '\n') stop += 1;
        base = try std.mem.concat(ctx.arena, u8, &.{ old[0..s], old[stop..] });
    } else if (remove) return;
    var new: []const u8 = base;
    if (!remove) {
        var esc: Io.Writer.Allocating = .init(ctx.arena);
        try std.json.Stringify.encodeJsonString(exe, .{}, &esc.writer);
        const sep: []const u8 = if (base.len > 0 and base[base.len - 1] != '\n') "\n" else "";
        new = try std.fmt.allocPrint(ctx.arena, "{s}{s}{s}\n[mcp_servers.zig-anything]\ncommand = {s}\nargs = [\"mcp\"]\n{s}\n", .{ base, sep, start, esc.written(), end });
    }
    try changes.append(ctx.arena, .{ .path = path, .action = if (remove) "removed [mcp_servers.zig-anything]" else "set [mcp_servers.zig-anything]" });
    if (dry) return;
    if (old.len > 0 and !no_backup) try cwd.writeFile(ctx.io, .{ .sub_path = try std.fmt.allocPrint(ctx.arena, "{s}.zig-anything.bak", .{path}), .data = old });
    if (std.fs.path.dirname(path)) |d| try cwd.createDirPath(ctx.io, d);
    try cwd.writeFile(ctx.io, .{ .sub_path = path, .data = new });
}

fn editSkill(ctx: Ctx, dir: []const u8, remove: bool, dry: bool, changes: *std.ArrayList(Change)) !void {
    const cwd = Io.Dir.cwd();
    const path = try std.fs.path.join(ctx.arena, &.{ dir, "SKILL.md" });
    if (remove) {
        if (!exists(ctx.io, path)) return;
        try changes.append(ctx.arena, .{ .path = path, .action = "removed skill" });
        if (!dry) {
            cwd.deleteFile(ctx.io, path) catch {};
            cwd.deleteDir(ctx.io, dir) catch {};
        }
        return;
    }
    try changes.append(ctx.arena, .{ .path = path, .action = "wrote skill" });
    if (dry) return;
    try cwd.createDirPath(ctx.io, dir);
    try cwd.writeFile(ctx.io, .{ .sub_path = path, .data = skill });
}

fn stringArray(arena: Allocator, items: []const []const u8) !std.json.Value {
    var arr: std.json.Array = .init(arena);
    for (items) |s| try arr.append(.{ .string = s });
    return .{ .array = arr };
}

/// setup --no-backup: change settings files in place without a .zig-anything.bak copy.
var no_backup = false;

pub fn cmdSetup(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try unitcmd.parseArgs(ctx, args, &.{ "agent", "home", "exe" }, &.{ "remove", "dry-run", "no-backup" });
    no_backup = a.has("no-backup");
    const home = a.get("home") orelse ctx.env.get("HOME") orelse {
        try ctx.err.writeAll("error: HOME is not set; pass --home\n");
        return 2;
    };
    const exe = a.get("exe") orelse try std.process.executablePathAlloc(ctx.io, ctx.arena);
    const remove = a.has("remove");
    const dry = a.has("dry-run");
    const j = struct {
        fn p(arena: Allocator, parts: []const []const u8) ![]const u8 {
            return std.fs.path.join(arena, parts);
        }
    }.p;

    var agents: std.ArrayList(Agent) = .empty;
    if (a.all("agent").len > 0) {
        for (a.all("agent")) |name| try agents.append(ctx.arena, std.meta.stringToEnum(Agent, name) orelse {
            try ctx.err.print("error: unknown agent {s} (claude, codex, cursor, gemini, opencode)\n", .{name});
            return error.Usage;
        });
    } else {
        if (exists(ctx.io, try j(ctx.arena, &.{ home, ".claude.json" })) or dirExists(ctx.io, try j(ctx.arena, &.{ home, ".claude" }))) try agents.append(ctx.arena, .claude);
        if (dirExists(ctx.io, try j(ctx.arena, &.{ home, ".codex" }))) try agents.append(ctx.arena, .codex);
        if (dirExists(ctx.io, try j(ctx.arena, &.{ home, ".cursor" }))) try agents.append(ctx.arena, .cursor);
        if (dirExists(ctx.io, try j(ctx.arena, &.{ home, ".gemini" }))) try agents.append(ctx.arena, .gemini);
        if (dirExists(ctx.io, try j(ctx.arena, &.{ home, ".config", "opencode" }))) try agents.append(ctx.arena, .opencode);
        if (agents.items.len == 0) {
            try ctx.err.writeAll("no agent configuration found under HOME; pass --agent claude|codex|cursor|gemini|opencode\n");
            return 2;
        }
    }

    var changes: std.ArrayList(Change) = .empty;
    for (agents.items) |ag| {
        var std_entry: std.json.ObjectMap = .empty;
        if (ag == .claude) try std_entry.put(ctx.arena, "type", .{ .string = "stdio" });
        try std_entry.put(ctx.arena, "command", .{ .string = exe });
        try std_entry.put(ctx.arena, "args", try stringArray(ctx.arena, &.{"mcp"}));
        const entry: ?std.json.Value = if (remove) null else .{ .object = std_entry };
        switch (ag) {
            .claude => {
                try editJson(ctx, try j(ctx.arena, &.{ home, ".claude.json" }), "mcpServers", entry, dry, &changes);
                try editSkill(ctx, try j(ctx.arena, &.{ home, ".claude", "skills", "zig-anything" }), remove, dry, &changes);
            },
            .codex => {
                try editToml(ctx, try j(ctx.arena, &.{ home, ".codex", "config.toml" }), exe, remove, dry, &changes);
                try editSkill(ctx, try j(ctx.arena, &.{ home, ".codex", "skills", "zig-anything" }), remove, dry, &changes);
            },
            .cursor => try editJson(ctx, try j(ctx.arena, &.{ home, ".cursor", "mcp.json" }), "mcpServers", entry, dry, &changes),
            .gemini => try editJson(ctx, try j(ctx.arena, &.{ home, ".gemini", "settings.json" }), "mcpServers", entry, dry, &changes),
            .opencode => {
                var oc: std.json.ObjectMap = .empty;
                try oc.put(ctx.arena, "type", .{ .string = "local" });
                try oc.put(ctx.arena, "command", try stringArray(ctx.arena, &.{ exe, "mcp" }));
                try oc.put(ctx.arena, "enabled", .{ .bool = true });
                try editJson(ctx, try j(ctx.arena, &.{ home, ".config", "opencode", "opencode.json" }), "mcp", if (remove) null else .{ .object = oc }, dry, &changes);
                try editSkill(ctx, try j(ctx.arena, &.{ home, ".config", "opencode", "skills", "zig-anything" }), remove, dry, &changes);
            },
        }
    }
    for (changes.items) |c| try ctx.out.print("{s}{s}: {s}\n", .{ if (dry) "(dry run) " else "", c.path, c.action });
    if (changes.items.len == 0) try ctx.out.writeAll("nothing to change\n");
    return 0;
}

// ------------------------------------------------------------ doctor

pub fn cmdDoctor(ctx: Ctx, args: []const []const u8) !u8 {
    _ = args;
    const checks = [_]struct { name: []const u8, argv: []const []const u8, langs: []const u8 }{
        .{ .name = "zig", .argv = &.{ unitcmd.zigExe(ctx.env), "version" }, .langs = "required" },
        .{ .name = "python3", .argv = &.{ "python3", "--version" }, .langs = "Python and C units, whole-app tests" },
        .{ .name = "node", .argv = &.{ "node", "--version" }, .langs = "TypeScript/JavaScript units (22.6+)" },
        .{ .name = "go", .argv = &.{ "go", "version" }, .langs = "Go units" },
        .{ .name = "ruby", .argv = &.{ "ruby", "--version" }, .langs = "Ruby units" },
        .{ .name = "java", .argv = &.{ "java", "--version" }, .langs = "Java units (21+)" },
        .{ .name = "php", .argv = &.{ "php", "--version" }, .langs = "PHP units (8.1+, ext-ffi)" },
        .{ .name = "kotlinc", .argv = &.{ "kotlinc", "-version" }, .langs = "Kotlin units" },
        .{ .name = "dotnet", .argv = &.{ "dotnet", "--version" }, .langs = "C# units (.NET SDK 8+)" },
        .{ .name = "pwsh", .argv = &.{ "pwsh", "-NoProfile", "-c", "$PSVersionTable.PSVersion.ToString()" }, .langs = "PowerShell units (7.4+)" },
        .{ .name = "javac", .argv = &.{ "javac", "--version" }, .langs = "Java units" },
    };
    var zig_ok = false;
    for (checks) |c| {
        const r = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = c.argv, .timeout_ms = 20_000 }) catch null;
        if (r != null and r.?.ok()) {
            const text = if (r.?.stdout.len > 0) r.?.stdout else r.?.stderr;
            var line = std.mem.trim(u8, std.mem.sliceTo(text, '\n'), " \r");
            // Skip JVM banner lines.
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |l| if (!std.mem.startsWith(u8, l, "Picked up")) {
                line = std.mem.trim(u8, l, " \r");
                break;
            };
            try ctx.out.print("ok      {s:<8} {s:<40} {s}\n", .{ c.name, line[0..@min(line.len, 40)], c.langs });
            if (std.mem.eql(u8, c.name, "zig")) zig_ok = true;
        } else {
            try ctx.out.print("missing {s:<8} {s:<40} {s}\n", .{ c.name, "", c.langs });
        }
    }
    return if (zig_ok) 0 else 1;
}
