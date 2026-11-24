//! HTTP mode of whole-app recording: start the server, send each input as a
//! request, and record status, content type and body.
//!
//! `app record --http PORT -- <server command>` starts the server with
//! PORT=<port> in a sandbox folder, waits until the port accepts
//! connections, then sends one request per input line:
//!   {"name": "...", "method": "GET", "path": "/x?y=1", "headers": [["K","V"]], "body": "..."}
//! The server is started twice (two passes) so that values that change
//! between runs become wildcards, as in CLI mode.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const case = @import("case.zig");
const normalize = @import("normalize.zig");
const pattern = @import("pattern.zig");
const appstate = @import("appstate.zig");
const record = @import("record.zig");
const replay = @import("replay.zig");

pub const Response = struct {
    status: u16,
    content_type: []const u8,
    body: []const u8,
};

pub const Request = struct {
    method: []const u8,
    path: []const u8,
    headers: []const [2][]const u8 = &.{},
    body: []const u8 = "",
};

fn sleepMs(io: Io, ms: i64) void {
    (Io.Clock.Duration{ .raw = .fromMilliseconds(ms), .clock = .awake }).sleep(io) catch {};
}

/// One HTTP/1.1 request with `Connection: close`; reads until the server
/// closes. Handles Content-Length and chunked bodies.
pub fn send(arena: Allocator, io: Io, port: u16, req: Request) !Response {
    const addr = try Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    const w = &sw.interface;
    try w.print("{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\nUser-Agent: zig-anything\r\n", .{ req.method, req.path, port });
    for (req.headers) |h| try w.print("{s}: {s}\r\n", .{ h[0], h[1] });
    if (req.body.len > 0 or !std.mem.eql(u8, req.method, "GET")) try w.print("Content-Length: {d}\r\n", .{req.body.len});
    try w.writeAll("\r\n");
    try w.writeAll(req.body);
    try w.flush();

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const raw = try sr.interface.allocRemaining(arena, .limited(64 << 20));
    return parseResponse(arena, raw);
}

pub fn parseResponse(arena: Allocator, raw: []const u8) !Response {
    const head_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.BadResponse;
    var lines = std.mem.splitSequence(u8, raw[0..head_end], "\r\n");
    const status_line = lines.next() orelse return error.BadResponse;
    var parts = std.mem.tokenizeScalar(u8, status_line, ' ');
    _ = parts.next();
    const status = std.fmt.parseInt(u16, parts.next() orelse return error.BadResponse, 10) catch return error.BadResponse;
    var content_type: []const u8 = "";
    var chunked = false;
    var length: ?usize = null;
    while (lines.next()) |l| {
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const k = std.mem.trim(u8, l[0..colon], " ");
        const v = std.mem.trim(u8, l[colon + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(k, "content-type")) content_type = try arena.dupe(u8, v);
        if (std.ascii.eqlIgnoreCase(k, "transfer-encoding") and std.ascii.findIgnoreCase(v, "chunked") != null) chunked = true;
        if (std.ascii.eqlIgnoreCase(k, "content-length")) length = std.fmt.parseInt(usize, v, 10) catch null;
    }
    var body = raw[head_end + 4 ..];
    if (chunked) {
        var out: std.ArrayList(u8) = .empty;
        var rest = body;
        while (true) {
            const nl = std.mem.indexOf(u8, rest, "\r\n") orelse break;
            const size_txt = std.mem.trim(u8, std.mem.sliceTo(rest[0..nl], ';'), " ");
            const size = std.fmt.parseInt(usize, size_txt, 16) catch break;
            if (size == 0) break;
            const start = nl + 2;
            if (start + size > rest.len) break;
            try out.appendSlice(arena, rest[start .. start + size]);
            rest = rest[@min(rest.len, start + size + 2)..];
        }
        body = out.items;
    } else if (length) |n| {
        body = body[0..@min(n, body.len)];
    }
    return .{ .status = status, .content_type = content_type, .body = body };
}

pub const Server = struct {
    child: std.process.Child,
    sandbox: []const u8,

    pub fn start(arena: Allocator, io: Io, parent_env: *const std.process.Environ.Map, command: []const []const u8, env: []const []const u8, port: u16, ready_ms: u64, files_in: []const [2][]const u8) !Server {
        var rnd: [8]u8 = undefined;
        io.random(&rnd);
        const base = if (parent_env.get("TMPDIR")) |t| (if (t.len > 0) std.mem.trimEnd(u8, t, "/") else "/tmp") else "/tmp";
        const sandbox = try std.fmt.allocPrint(arena, "{s}/za-http-{s}", .{ base, std.fmt.bytesToHex(rnd, .lower) });
        try Io.Dir.cwd().createDirPath(io, sandbox);
        // --fresh: the server starts from the project's files.
        if (files_in.len > 0) {
            var sb = try Io.Dir.cwd().openDir(io, sandbox, .{});
            defer sb.close(io);
            for (files_in) |f| {
                if (std.fs.path.dirname(f[0])) |d| try sb.createDirPath(io, d);
                try sb.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
            }
        }
        var map: std.process.Environ.Map = .init(arena);
        if (parent_env.get("PATH")) |p| try map.put("PATH", p);
        try map.put("HOME", sandbox);
        try map.put("LANG", "C.UTF-8");
        try map.put("LC_ALL", "C.UTF-8");
        try map.put("TZ", "UTC");
        try map.put("PORT", try std.fmt.allocPrint(arena, "{d}", .{port}));
        for (env) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            try map.put(kv[0..eq], kv[eq + 1 ..]);
        }
        const child = try std.process.spawn(io, .{
            .argv = command,
            .cwd = .{ .path = sandbox },
            .environ_map = &map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        var s: Server = .{ .child = child, .sandbox = sandbox };
        // Wait until the port accepts connections.
        var waited: u64 = 0;
        const addr = try Io.net.IpAddress.parse("127.0.0.1", port);
        while (true) {
            if (addr.connect(io, .{ .mode = .stream })) |st| {
                st.close(io);
                return s;
            } else |_| {}
            if (waited >= ready_ms) {
                s.stop(io);
                return error.ServerNotReady;
            }
            sleepMs(io, 50);
            waited += 50;
        }
    }

    pub fn stop(s: *Server, io: Io) void {
        s.child.kill(io);
        Io.Dir.cwd().deleteTree(io, s.sandbox) catch {};
    }
};

fn requestOf(in: case.Input) Request {
    return .{ .method = in.method orelse "GET", .path = in.path orelse "/", .headers = in.headers, .body = in.body orelse "" };
}

pub fn recordHttp(arena: Allocator, io: Io, parent_env: *const std.process.Environ.Map, opts: record.Options, port: u16, inputs: []const case.Input, log: *Io.Writer) !record.Summary {
    const resolved = try record.resolveCommand(arena, io, opts.command);
    var set = try normalize.Set.init(arena, opts.normalizers);
    defer set.deinit(arena);

    // Two passes, each with a fresh server.
    var passes: [2][]Response = undefined;
    var fx: [2][][]const u8 = undefined;
    var sandboxes: [2][]const u8 = undefined;
    const sinks = try record.startSinks(io, opts.effects, log);
    defer if (sinks) |s| s.stop();
    const sink_env: []const []const u8 = if (sinks) |s| try std.mem.concat(arena, []const u8, &.{ try s.env(arena), try appstate.effectEnv(arena, s, opts.effect_env) }) else &.{};
    const fresh = appstate.loadFresh(arena, io, opts.fresh) catch |e| {
        try log.print("error: --fresh: {s}\n", .{@errorName(e)});
        return error.Reported;
    };
    var dumps: [2][][]const u8 = undefined;
    const argv = try std.mem.concat(arena, []const u8, &.{ resolved.argv, opts.server_args });
    for (0..2) |pass| {
        if (opts.db_reset) |cmd| _ = try appstate.shell(arena, io, parent_env, opts.env, cmd, "--db-reset", log);
        var server = Server.start(arena, io, parent_env, argv, try std.mem.concat(arena, []const u8, &.{ opts.env, sink_env }), port, opts.timeout_ms, fresh) catch |e| {
            try log.print("error: the server did not accept connections on port {d}: {s}\n", .{ port, @errorName(e) });
            return error.Reported;
        };
        defer server.stop(io);
        sandboxes[pass] = server.sandbox;
        passes[pass] = try arena.alloc(Response, inputs.len);
        fx[pass] = try arena.alloc([]const u8, inputs.len);
        dumps[pass] = try arena.alloc([]const u8, inputs.len);
        if (sinks) |s| _ = try s.take(arena);
        for (inputs, 0..) |in, i| {
            passes[pass][i] = send(arena, io, port, requestOf(in)) catch |e| .{ .status = 0, .content_type = "", .body = try std.fmt.allocPrint(arena, "<no response: {s}>", .{@errorName(e)}) };
            if (opts.pace_ms > 0) sleepMs(io, @intCast(opts.pace_ms));
            fx[pass][i] = if (sinks) |s| try s.take(arena) else "";
            dumps[pass][i] = if (opts.db_dump) |cmd| try appstate.shell(arena, io, parent_env, opts.env, cmd, "--db-dump", log) else "";
        }
    }

    const cwd = Io.Dir.cwd();
    const cases_path = try std.fs.path.join(arena, &.{ opts.out_dir, case.cases_dir });
    cwd.deleteTree(io, cases_path) catch {};
    try cwd.createDirPath(io, cases_path);
    var summary: record.Summary = .{};
    var used: std.StringHashMapUnmanaged(void) = .empty;
    for (inputs, 0..) |in, i| {
        const r1 = passes[0][i];
        const r2 = passes[1][i];
        const raw = in.name orelse try std.fmt.allocPrint(arena, "r{d:0>4}", .{i + 1});
        var name = try case.sanitizeName(arena, raw);
        var n: usize = 2;
        while (used.contains(name)) : (n += 1) name = try std.fmt.allocPrint(arena, "{s}-{d}", .{ try case.sanitizeName(arena, raw), n });
        try used.put(arena, name, {});

        var c: case.Case = .{
            .name = name,
            .args = &.{},
            .http_method = in.method orelse "GET",
            .http_path = in.path orelse "/",
            .http_headers = in.headers,
            .http_status = r1.status,
            .http_content_type = r1.content_type,
            .stdin = in.body != null,
            .exit = null,
            .flaky = r1.status != r2.status or !std.mem.eql(u8, r1.content_type, r2.content_type),
        };
        const body = try record.outputPattern(arena, &set, r1.body, sandboxes[0], r2.body, sandboxes[1], &c.flaky, &summary.wildcards);
        c.stdout_binary = body.binary;
        const dir_path = try std.fs.path.join(arena, &.{ cases_path, name });
        try cwd.createDirPath(io, dir_path);
        var dir = try cwd.openDir(io, dir_path, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "stdout", .data = body.text });
        try dir.writeFile(io, .{ .sub_path = "stderr", .data = "" });
        if (in.body) |b| try dir.writeFile(io, .{ .sub_path = "stdin", .data = b });
        if (sinks != null) {
            const ep = try record.outputPattern(arena, &set, fx[0][i], sandboxes[0], fx[1][i], sandboxes[1], &c.flaky, &summary.wildcards);
            try dir.writeFile(io, .{ .sub_path = "effects", .data = ep.text });
            c.effects = true;
        }
        if (opts.db_dump != null) {
            const dp = try record.outputPattern(arena, &set, dumps[0][i], sandboxes[0], dumps[1][i], sandboxes[1], &c.flaky, &summary.wildcards);
            try dir.writeFile(io, .{ .sub_path = "db", .data = dp.text });
            c.db = true;
        }
        try dir.writeFile(io, .{ .sub_path = "case.json", .data = try case.writeJson(arena, c) });
        summary.cases += 1;
        if (c.flaky) {
            summary.flaky += 1;
            try log.print("warning: case {s} is flaky (status or content type changed between runs)\n", .{name});
        }
    }
    const config = try record.configOf(arena, opts, resolved.fingerprint, port);
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ opts.out_dir, "app.json" }), .data = try case.writeJson(arena, config) });
    return summary;
}

pub fn replayHttp(arena: Allocator, io: Io, parent_env: *const std.process.Environ.Map, opts: replay.Options, config: case.AppConfig, set: *const normalize.Set, cases: []const case.Case, bodies: []const []const u8, request_bodies: []const ?[]const u8, sinks: ?*@import("effects.zig").Sinks, sink_env: []const []const u8, log: *Io.Writer) ![]replay.CaseResult {
    const port = opts.port orelse config.http_port.?;
    const resolved = try record.resolveCommand(arena, io, opts.command);
    const fresh = appstate.loadFresh(arena, io, config.fresh) catch |e| {
        try log.print("error: --fresh: {s}\n", .{@errorName(e)});
        return error.Reported;
    };
    if (config.db_reset) |cmd| _ = try appstate.shell(arena, io, parent_env, config.env, cmd, "--db-reset", log);
    const argv = try std.mem.concat(arena, []const u8, &.{ resolved.argv, config.server_args });
    var server = Server.start(arena, io, parent_env, argv, try std.mem.concat(arena, []const u8, &.{ config.env, opts.extra_env, sink_env }), port, opts.timeout_ms orelse config.timeout_ms, fresh) catch |e| {
        try log.print("error: the server did not accept connections on port {d}: {s}\n", .{ port, @errorName(e) });
        return error.Reported;
    };
    defer server.stop(io);
    var results: std.ArrayList(replay.CaseResult) = .empty;
    for (cases, bodies, request_bodies) |c, want_body, req_body| {
        const r = send(arena, io, port, .{ .method = c.http_method orelse "GET", .path = c.http_path orelse "/", .headers = c.http_headers, .body = req_body orelse "" }) catch |e| Response{ .status = 0, .content_type = "", .body = try std.fmt.allocPrint(arena, "<no response: {s}>", .{@errorName(e)}) };
        var diffs: std.ArrayList(replay.Diff) = .empty;
        if (r.status != (c.http_status orelse 0)) try diffs.append(arena, .{ .what = "status", .expected = try std.fmt.allocPrint(arena, "{d}", .{c.http_status orelse 0}), .actual = try std.fmt.allocPrint(arena, "{d}", .{r.status}) });
        if (!std.mem.eql(u8, r.content_type, c.http_content_type orelse "")) try diffs.append(arena, .{ .what = "content-type", .expected = c.http_content_type orelse "", .actual = r.content_type });
        if (config.pace_ms > 0) sleepMs(io, @intCast(config.pace_ms));
        try replay.compareOutputTol(arena, set, "body", c.stdout_binary, want_body, r.body, server.sandbox, config.float_tolerance, &diffs);
        if (c.db) if (config.db_dump) |cmd| {
            const want = Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ opts.out_dir, case.cases_dir, c.name, "db" }), arena, .limited(256 << 20)) catch "";
            const got = try appstate.shell(arena, io, parent_env, config.env, cmd, "--db-dump", log);
            try replay.compareOutputTol(arena, set, "db", false, want, got, server.sandbox, config.float_tolerance, &diffs);
        };
        if (sinks) |s| {
            const got = try s.take(arena);
            if (c.effects) {
                const want = Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ opts.out_dir, case.cases_dir, c.name, "effects" }), arena, .limited(256 << 20)) catch "";
                try replay.compareEffects(arena, set, want, got, server.sandbox, &diffs);
            }
        }
        const args = try arena.dupe([]const u8, &.{ c.http_method orelse "GET", c.http_path orelse "/" });
        try results.append(arena, .{ .name = c.name, .args = args, .flaky = c.flaky, .pass = diffs.items.len == 0, .diffs = diffs.items });
    }
    return results.items;
}

test "parse responses: content length and chunked" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r1 = try parseResponse(a, "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 4\r\n\r\nnopeEXTRA");
    try std.testing.expectEqual(@as(u16, 404), r1.status);
    try std.testing.expectEqualStrings("text/plain", r1.content_type);
    try std.testing.expectEqualStrings("nope", r1.body);
    const r2 = try parseResponse(a, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n");
    try std.testing.expectEqualStrings("abcde", r2.body);
}
