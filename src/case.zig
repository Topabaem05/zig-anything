//! On-disk formats for whole-app recording (schema `zig-anything/app-case@1`).
//!
//! Layout under the output folder (default `zig-anything/`):
//!
//!   app.json                     recording settings: command, normalizers, env
//!   app-cases/<name>/case.json   one case: argv, exit status, flags
//!   app-cases/<name>/stdin       optional stdin bytes
//!   app-cases/<name>/in/...      optional input files copied into the sandbox
//!   app-cases/<name>/stdout      stdout pattern
//!   app-cases/<name>/stderr      stderr pattern
//!   app-cases/<name>/out/...     patterns of files the program wrote
//!   app-cases/<name>/effects     pattern of the email and webhooks it sent
//!                                (only with `--effects`)
//!
//! See docs/case-format.md.

const std = @import("std");
const Allocator = std.mem.Allocator;
const normalize = @import("normalize.zig");

pub const app_schema = "zig-anything/app@1";
pub const case_schema = "zig-anything/app-case@1";
pub const cases_dir = "app-cases";

/// One line of `inputs.jsonl`.
pub const Input = struct {
    name: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    stdin: ?[]const u8 = null,
    env: []const []const u8 = &.{},
    /// Input files: list of `[path, content]` pairs.
    files: []const [2][]const u8 = &.{},
    /// HTTP mode: request method, path, headers and body.
    method: ?[]const u8 = null,
    path: ?[]const u8 = null,
    headers: []const [2][]const u8 = &.{},
    body: ?[]const u8 = null,
};

pub const Fingerprint = struct {
    path: []const u8,
    sha256: []const u8,
};

pub const AppConfig = struct {
    schema: []const u8 = app_schema,
    /// The original command, as given after `--`.
    command: []const []const u8,
    /// Hashes of command arguments that are files (the original's source).
    fingerprint: []const Fingerprint = &.{},
    normalizers: []const normalize.Spec = &.{},
    /// Environment given to every run (`KEY=VALUE`), before case env.
    env: []const []const u8 = &.{},
    timeout_ms: u64 = 30_000,
    /// HTTP mode: the port the server listens on (it gets PORT=<port>).
    http_port: ?u16 = null,
    /// Side effects recorded per case: "smtp", "http" (see effects.zig).
    effects: []const []const u8 = &.{},
    /// --fresh: project files and folders every case starts from (copied
    /// into each case's in/ files).
    fresh: []const []const u8 = &.{},
    /// Shell commands run in the project root: before each case (CLI) or
    /// server start (HTTP), and after each case or request (its output is
    /// recorded in the `db` sidecar).
    db_reset: ?[]const u8 = null,
    db_dump: ?[]const u8 = null,
    /// HTTP: arguments every server start gets after the command.
    server_args: []const []const u8 = &.{},
    /// HTTP: milliseconds to wait after each response.
    pace_ms: u64 = 0,
    /// Numbers in outputs match within this relative tolerance (absolute
    /// below 1); 0 compares text exactly.
    float_tolerance: f64 = 0,
    /// Written files of raw floats compared value by value: [path, "f32le"|"f64le"].
    float_files: []const [2][]const u8 = &.{},
    /// App settings pointed at the sinks: "VAR=http-url", "VAR=smtp-port", ...
    effect_env: []const []const u8 = &.{},
};

pub const Case = struct {
    schema: []const u8 = case_schema,
    name: []const u8,
    args: []const []const u8,
    env: []const []const u8 = &.{},
    stdin: bool = false,
    files_in: []const []const u8 = &.{},
    /// Exit code, or null when the program ended by a signal or timed out.
    exit: ?u8 = null,
    signal: ?[]const u8 = null,
    timeout: bool = false,
    /// The two recording runs disagreed on exit status or written files.
    flaky: bool = false,
    stdout_binary: bool = false,
    stderr_binary: bool = false,
    files_out: []const []const u8 = &.{},
    /// Paths in `files_out` that are stored and compared as raw bytes.
    files_binary: []const []const u8 = &.{},
    /// HTTP mode: the request (body in the `stdin` sidecar) and the response
    /// status and content type (body pattern in the `stdout` sidecar).
    http_method: ?[]const u8 = null,
    http_path: ?[]const u8 = null,
    http_headers: []const [2][]const u8 = &.{},
    http_status: ?u16 = null,
    http_content_type: ?[]const u8 = null,
    /// The `effects` sidecar holds what the program sent.
    effects: bool = false,
    /// Input files the program removed.
    files_removed: []const []const u8 = &.{},
    /// The `db` sidecar holds the --db-dump output after the case.
    db: bool = false,
};

pub fn parseInputs(arena: Allocator, text: []const u8) ![]Input {
    var list: std.ArrayList(Input) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var line_no: usize = 0;
    while (it.next()) |raw| {
        line_no += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const parsed = std.json.parseFromSliceLeaky(Input, arena, line, .{}) catch |err| {
            std.log.err("inputs line {d}: {s}", .{ line_no, @errorName(err) });
            return error.InvalidInputs;
        };
        try list.append(arena, parsed);
    }
    return list.toOwnedSlice(arena);
}

/// Case names become folder names: keep `[A-Za-z0-9._-]`, map the rest to `_`.
pub fn sanitizeName(arena: Allocator, name: []const u8) ![]u8 {
    const out = try arena.dupe(u8, if (name.len == 0) "case" else name);
    for (out) |*c| {
        if (!(std.ascii.isAlphanumeric(c.*) or c.* == '.' or c.* == '_' or c.* == '-')) c.* = '_';
    }
    if (out[0] == '.') out[0] = '_';
    return out;
}

pub fn writeJson(gpa: Allocator, value: anytype) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.writeByte('\n');
    return aw.toOwnedSlice();
}

test "parse inputs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const inputs = try parseInputs(arena.allocator(),
        \\# comment
        \\{"name":"up","args":["upper","hi"]}
        \\
        \\{"args":["words"],"stdin":"a b a\n","files":[["in.txt","x"]],"env":["K=V"]}
    );
    try std.testing.expectEqual(@as(usize, 2), inputs.len);
    try std.testing.expectEqualStrings("up", inputs[0].name.?);
    try std.testing.expectEqualStrings("a b a\n", inputs[1].stdin.?);
    try std.testing.expectEqualStrings("in.txt", inputs[1].files[0][0]);
}

test "case json round trip" {
    const gpa = std.testing.allocator;
    const c: Case = .{ .name = "div-neg", .args = &.{ "div", "-7", "2" }, .exit = 0, .files_out = &.{"o.txt"} };
    const text = try writeJson(gpa, c);
    defer gpa.free(text);
    const back = try std.json.parseFromSlice(Case, gpa, text, .{});
    defer back.deinit();
    try std.testing.expectEqualStrings("div-neg", back.value.name);
    try std.testing.expectEqual(@as(?u8, 0), back.value.exit);
    try std.testing.expectEqualStrings("-7", back.value.args[1]);
}

test "sanitize names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a_b-c.1", try sanitizeName(arena.allocator(), "a/b-c.1"));
    try std.testing.expectEqualStrings("_x", try sanitizeName(arena.allocator(), ".x"));
}
