//! Unit mode files (schemas `zig-anything/unit@1` and `zig-anything/cases@1`).
//!
//!   zig-anything/units/<name>/unit.json    what is ported and how to call it
//!   zig-anything/units/<name>/cases.jsonl  recorded calls, one per line:
//!       {"fn":"f","args":[...],"ok":<value>}
//!       {"fn":"f","args":[...],"err":{"type":"ValueError","message":"..."}}
//!       {"fn":"f","args":[...],"crash":"crash:SEGV"}          (C units)
//!     A line may carry "flaky":true when two recording runs disagreed;
//!     diff skips those lines.
//!   zig-anything/units/<name>/diff.json    result of the last diff
//!   zig/<name>/                            the Zig port (build.zig, src/port.zig, ...)

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const value = @import("value.zig");

pub const unit_schema = "zig-anything/unit@1";
pub const root_dir = "zig-anything";

pub const Param = struct {
    name: []const u8,
    /// Type in the generator dialect (see gen.zig).
    type: []const u8 = "num",
    /// C units: the declared C type, e.g. "const char *".
    ctype: ?[]const u8 = null,
    /// "kw": keyword-only (Python). Callers pass it by name; the port gets
    /// it in this position like the others.
    kind: ?[]const u8 = null,
    /// The original declares a default; callers may leave it out.
    optional: bool = false,
    /// Ruby and JS: the default as a literal in the source language (Ruby
    /// source, or JSON for JS), when it is one; wrappers fill omitted
    /// arguments with it.
    default: ?[]const u8 = null,
};

pub const Function = struct {
    name: []const u8,
    params: []const Param = &.{},
    returns: []const u8 = "any",
    /// C units: declared C return type.
    creturns: ?[]const u8 = null,
    /// JS units: "function" (rebindable by enable), "const", "let".
    /// "class": a class (Python); `params` are the constructor's, `methods`
    /// its public methods. A class case's args are [constructor args,
    /// [[method, args], ...]] and its ok value the outcome of each call:
    /// {"ok": value} or {"err": {"type": name}}, up to the first error.
    kind: ?[]const u8 = null,
    methods: []const Function = &.{},
    /// JS: an async function (callers get a Promise; the port is synchronous).
    awaits: bool = false,
    /// TS type parameters (`<T, U>`): kept in JS unless bridged with --as-json.
    generics: []const []const u8 = &.{},
    /// C#: the class that declares the method (full name) and the method's
    /// own name (`name` is unique in the unit: Class_Method on a clash).
    owner: ?[]const u8 = null,
    method: ?[]const u8 = null,
    /// PowerShell: the function's param() block, as written (the wrapper
    /// redeclares the function with it).
    signature: ?[]const u8 = null,
    line: u32 = 0,
};

pub fn isClass(f: Function) bool {
    return if (f.kind) |k| std.mem.eql(u8, k, "class") else false;
}

/// A batch class: the items of `param` cross the bridge once and stay in
/// Zig; each run calls `fn` over all of them (on all cores) with the other
/// arguments.
pub const BatchSpec = struct {
    @"fn": []const u8,
    param: []const u8,
};

/// A function left in the original language, and why.
pub const Kept = struct {
    name: []const u8,
    reason: []const u8,
};

pub const Unit = struct {
    schema: []const u8 = unit_schema,
    name: []const u8,
    lang: []const u8,
    /// Original source file, relative to the project root.
    source: []const u8,
    /// SHA-256 of the source at record time ("" before the first record).
    source_sha256: []const u8 = "",
    functions: []const Function,
    /// Zig port project folder.
    port_dir: []const u8,
    /// Generated wrapper that callers import (relative to the project root).
    wrapper: []const u8,
    /// Library base name: `lib<lib_base>.so`, `<lib_base>.wasm`, ...
    lib_base: []const u8,
    /// Program that runs the driver (python3, node, ...).
    interpreter: []const u8,
    /// Ruby units: the module that holds the functions. Go: the package.
    /// Java: the class.
    module: ?[]const u8 = null,
    /// C units: flags for compiling the original with `zig cc`.
    cflags: []const []const u8 = &.{},
    /// Build settings of the port (set by `tune --apply` or by hand):
    /// CPU model for -Dcpu (null: the build machine's CPU; package uses
    /// "baseline" unless set), optimize mode (null: ReleaseSafe for diff,
    /// gate and package, ReleaseFast for bench), and the allocator behind
    /// zart: "smp" (default), "c" (libc malloc) or "page".
    cpu: ?[]const u8 = null,
    optimize: ?[]const u8 = null,
    allocator: []const u8 = "smp",
    batches: []const BatchSpec = &.{},
    /// Functions `bridge` left in the original language (--keep, generics).
    kept: []const Kept = &.{},
    /// JS: import the original from this module (built output) instead of
    /// `source` (record --module); packages resolve from this folder's
    /// node_modules when the original's own lookup fails (--resolve-from);
    /// extra node arguments for every driver run (--node-args).
    js_module: ?[]const u8 = null,
    resolve_from: ?[]const u8 = null,
    node_args: []const []const u8 = &.{},
    /// Recorded with --pin-clock: drivers fix the clock and random numbers
    /// of the original and call za_pin(1) on the port (see zart.time).
    pin_clock: bool = false,
    count: u32 = 200,
    seed: u64 = 1,
    float_tolerance: f64 = 0,
    ignore_key_order: bool = false,
    compare_messages: bool = false,
};

pub const Paths = struct {
    dir: []const u8,
    unit_json: []const u8,
    cases: []const u8,
    diff: []const u8,
};

pub fn paths(arena: Allocator, name: []const u8) !Paths {
    const dir = try std.fs.path.join(arena, &.{ root_dir, "units", name });
    return .{
        .dir = dir,
        .unit_json = try std.fs.path.join(arena, &.{ dir, "unit.json" }),
        .cases = try std.fs.path.join(arena, &.{ dir, "cases.jsonl" }),
        .diff = try std.fs.path.join(arena, &.{ dir, "diff.json" }),
    };
}

/// Accepts a unit name or a path to a unit.json.
pub fn load(arena: Allocator, io: Io, ref: []const u8) !struct { unit: Unit, paths: Paths } {
    const cwd = Io.Dir.cwd();
    const json_path = if (std.mem.endsWith(u8, ref, ".json")) ref else (try paths(arena, ref)).unit_json;
    const text = cwd.readFileAlloc(io, json_path, arena, .limited(16 << 20)) catch return error.UnknownUnit;
    const u = try std.json.parseFromSliceLeaky(Unit, arena, text, .{ .ignore_unknown_fields = true });
    return .{ .unit = u, .paths = try paths(arena, u.name) };
}

pub fn save(arena: Allocator, io: Io, u: Unit) !void {
    const p = try paths(arena, u.name);
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, p.dir);
    var aw: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(u, .{ .whitespace = .indent_2 }, &aw.writer);
    try aw.writer.writeByte('\n');
    try cwd.writeFile(io, .{ .sub_path = p.unit_json, .data = aw.written() });
}

pub fn sha256File(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    const data = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(512 << 20));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

pub const Case = struct {
    func: []const u8,
    /// JSON array text of the arguments (codec form).
    args: []const u8,
    outcome: value.Outcome,
    flaky: bool = false,
};

pub fn readCases(arena: Allocator, io: Io, path: []const u8) ![]Case {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 30)) catch return error.NoCases;
    var list: std.ArrayList(Case) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \r\t").len == 0) continue;
        const v = try value.parse(arena, line);
        if (v != .object) return error.InvalidCases;
        const f = v.object.get("fn") orelse return error.InvalidCases;
        const a = v.object.get("args") orelse return error.InvalidCases;
        const flaky = v.object.get("flaky");
        try list.append(arena, .{
            .func = f.string,
            .args = try value.render(arena, a),
            .outcome = try value.outcome(v),
            .flaky = flaky != null and flaky.? == .bool and flaky.?.bool,
        });
    }
    return list.toOwnedSlice(arena);
}

/// Writes one cases.jsonl line.
pub fn writeCase(w: *Io.Writer, func: []const u8, args_json: []const u8, outcome_json: []const u8, flaky: bool) !void {
    try w.writeAll("{\"fn\":");
    try std.json.Stringify.encodeJsonString(func, .{}, w);
    try w.writeAll(",\"args\":");
    try w.writeAll(args_json);
    // outcome_json is {"ok":...} / {"err":...} / {"crash":...}: splice its members.
    const inner = std.mem.trim(u8, outcome_json, " \r\n");
    if (inner.len >= 2 and inner[0] == '{') {
        try w.writeByte(',');
        try w.writeAll(inner[1 .. inner.len - 1]);
    }
    if (flaky) try w.writeAll(",\"flaky\":true");
    try w.writeAll("}\n");
}

/// Request line with keyword arguments (Python --inputs): the driver binds
/// them and answers with the full "args" next to the outcome.
pub fn writeRequestKw(w: *Io.Writer, func: []const u8, args_json: []const u8, kwargs_json: []const u8) !void {
    try w.writeAll("{\"fn\":");
    try std.json.Stringify.encodeJsonString(func, .{}, w);
    try w.writeAll(",\"args\":");
    try w.writeAll(args_json);
    try w.writeAll(",\"kwargs\":");
    try w.writeAll(kwargs_json);
    try w.writeAll("}\n");
}

/// Request line for a driver: {"fn":...,"args":[...]}.
pub fn writeRequest(w: *Io.Writer, func: []const u8, args_json: []const u8) !void {
    try w.writeAll("{\"fn\":");
    try std.json.Stringify.encodeJsonString(func, .{}, w);
    try w.writeAll(",\"args\":");
    try w.writeAll(args_json);
    try w.writeAll("}\n");
}

/// Unit names are lower-case identifiers: [a-z0-9_], not starting with a digit.
/// Index of the batched parameter, or null when the function or the
/// parameter is not in the unit.
pub fn batchParam(u: Unit, b: BatchSpec) ?struct { fn_index: usize, param_index: usize } {
    for (u.functions, 0..) |f, fi| if (std.mem.eql(u8, f.name, b.@"fn")) {
        for (f.params, 0..) |p, pi| if (std.mem.eql(u8, p.name, b.param)) return .{ .fn_index = fi, .param_index = pi };
        return null;
    };
    return null;
}

/// Class name of a batch: rgb_to_hsv -> RgbToHsvBatch, fuzzyScore -> FuzzyScoreBatch.
pub fn batchClassName(arena: Allocator, func: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var up = true;
    for (func) |c| {
        if (c == '_') {
            up = true;
            continue;
        }
        try out.append(arena, if (up) std.ascii.toUpper(c) else c);
        up = false;
    }
    try out.appendSlice(arena, "Batch");
    return out.toOwnedSlice(arena);
}

pub fn sanitizeName(arena: Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |c| {
        const l = std.ascii.toLower(c);
        try out.append(arena, if (std.ascii.isAlphanumeric(l)) l else '_');
    }
    if (out.items.len == 0 or std.ascii.isDigit(out.items[0])) try out.insert(arena, 0, 'u');
    return out.toOwnedSlice(arena);
}

test "case lines round trip" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: Io.Writer.Allocating = .init(a);
    try writeCase(&aw.writer, "f", "[1,\"x\"]", "{\"ok\":{\"$tuple\":[1.0]}}", false);
    try writeCase(&aw.writer, "g", "[]", "{\"err\":{\"type\":\"ValueError\",\"message\":\"m\"}}", true);
    try std.testing.expectEqualStrings(
        \\{"fn":"f","args":[1,"x"],"ok":{"$tuple":[1.0]}}
        \\{"fn":"g","args":[],"err":{"type":"ValueError","message":"m"},"flaky":true}
        \\
    , aw.written());
    var it = std.mem.splitScalar(u8, aw.written(), '\n');
    const v = try value.parse(a, it.next().?);
    const o = try value.outcome(v);
    try std.testing.expect(o == .ok);
}

test "batch class names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("RgbToHsvBatch", try batchClassName(arena.allocator(), "rgb_to_hsv"));
    try std.testing.expectEqualStrings("FuzzyScoreBatch", try batchClassName(arena.allocator(), "fuzzyScore"));
}

test "unit names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("color_sys", try sanitizeName(arena.allocator(), "Color-Sys"));
    try std.testing.expectEqualStrings("u3d", try sanitizeName(arena.allocator(), "3d"));
}
