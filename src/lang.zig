//! Language plugins for unit mode.
//!
//! Every language has a driver program that speaks one protocol: JSONL
//! requests `{"fn":..,"args":[..]}` on stdin, one outcome line per request on
//! stdout. Modes: `analyze <source>`, `original <unit.json>`,
//! `port <unit.json>`, `bench <unit.json> <cases.jsonl> <ms>`.
//! The driver files are embedded here and written to
//! `zig-anything/.drivers/` when needed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const unit_mod = @import("unit.zig");
const scaffold = @import("scaffold.zig");

pub const Lang = enum {
    python,
    c,
    js,
    go,
    ruby,
    java,
    php,
    kotlin,
    csharp,
    powershell,

    pub fn fromName(name: []const u8) ?Lang {
        if (std.mem.eql(u8, name, "ts") or std.mem.eql(u8, name, "typescript") or std.mem.eql(u8, name, "javascript")) return .js;
        if (std.mem.eql(u8, name, "py")) return .python;
        if (std.mem.eql(u8, name, "rb")) return .ruby;
        if (std.mem.eql(u8, name, "kt")) return .kotlin;
        if (std.mem.eql(u8, name, "cs") or std.mem.eql(u8, name, "c#")) return .csharp;
        if (std.mem.eql(u8, name, "ps1") or std.mem.eql(u8, name, "pwsh") or std.mem.eql(u8, name, "ps")) return .powershell;
        return std.meta.stringToEnum(Lang, name);
    }

    pub fn detect(path: []const u8) ?Lang {
        const ext = std.fs.path.extension(path);
        const table = [_]struct { []const u8, Lang }{
            .{ ".py", .python },       .{ ".c", .c },     .{ ".h", .c },       .{ ".js", .js },     .{ ".mjs", .js },
            .{ ".cjs", .js },          .{ ".ts", .js },   .{ ".mts", .js },    .{ ".go", .go },     .{ ".rb", .ruby },
            .{ ".java", .java },       .{ ".php", .php }, .{ ".kt", .kotlin }, .{ ".cs", .csharp }, .{ ".ps1", .powershell },
            .{ ".psm1", .powershell },
        };
        for (table) |e| if (std.mem.eql(u8, ext, e[0])) return e[1];
        return null;
    }

    /// Java and Kotlin share the JVM bridge.
    pub fn isJvm(l: Lang) bool {
        return l == .java or l == .kotlin;
    }

    pub fn target(l: Lang) scaffold.Target {
        return if (l == .js) .wasm else .native;
    }

    pub fn defaultInterpreter(l: Lang) []const u8 {
        return switch (l) {
            .python, .c => "python3",
            .js => "node",
            .go => "go",
            .ruby => "ruby",
            .java => "java",
            .php => "php",
            .kotlin => "java",
            .csharp => "dotnet",
            .powershell => "pwsh",
        };
    }
};

const python_codec = @embedFile("lang/python/codec.py");
const python_driver = @embedFile("lang/python/driver.py");
const python_wrapper = @embedFile("lang/python/wrapper.py");
const c_driver = @embedFile("lang/c/driver.py");
const js_codec = @embedFile("lang/js/codec.mjs");
const js_driver = @embedFile("lang/js/driver.mjs");
const js_wrapper = @embedFile("lang/js/wrapper.mjs");
const ruby_codec = @embedFile("lang/ruby/codec.rb");
const ruby_driver = @embedFile("lang/ruby/driver.rb");
const ruby_wrapper = @embedFile("lang/ruby/wrapper.rb");
pub const go_driver = @embedFile("lang/go/driver.go");
pub const go_wrapper = @embedFile("lang/go/wrapper.go");
pub const go_bench = @embedFile("lang/go/bench.go");
pub const java_driver = @embedFile("lang/java/Driver.java");
pub const java_wrapper = @embedFile("lang/java/Wrapper.java");
const php_codec = @embedFile("lang/php/codec.php");
const php_driver = @embedFile("lang/php/driver.php");
const php_wrapper = @embedFile("lang/php/wrapper.php");

pub const drivers_dir = unit_mod.root_dir ++ "/.drivers";

/// Writes the driver and returns the command prefix to run it.
pub fn driverArgv(arena: Allocator, io: Io, l: Lang, interpreter: []const u8) ![]const []const u8 {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, drivers_dir);
    switch (l) {
        .python, .c => {
            const name = if (l == .python) "python_driver.py" else "c_driver.py";
            const path = try std.fs.path.join(arena, &.{ drivers_dir, name });
            const body = if (l == .python) python_driver else c_driver;
            try cwd.writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(arena, u8, &.{ python_codec, "\n", body }) });
            return arena.dupe([]const u8, &.{ interpreter, "-I", path });
        },
        .js => {
            const path = try std.fs.path.join(arena, &.{ drivers_dir, "js_driver.mjs" });
            try cwd.writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(arena, u8, &.{ js_codec, "\n", js_driver }) });
            return arena.dupe([]const u8, &.{ interpreter, path });
        },
        .ruby => {
            const path = try std.fs.path.join(arena, &.{ drivers_dir, "ruby_driver.rb" });
            try cwd.writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(arena, u8, &.{ ruby_codec, "\n", ruby_driver }) });
            return arena.dupe([]const u8, &.{ interpreter, path });
        },
        .php => {
            const path = try std.fs.path.join(arena, &.{ drivers_dir, "php_driver.php" });
            const codec = try std.mem.replaceOwned(u8, arena, php_codec, "__CODEC__", "ZaCodec");
            try cwd.writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(arena, u8, &.{ "<?php\n", codec, "\n", php_driver }) });
            return arena.dupe([]const u8, &.{ interpreter, "-d", "ffi.enable=1", "-d", "display_errors=stderr", path });
        },
        .powershell => {
            const path = try @import("lang_powershell.zig").writeDriver(arena, io, drivers_dir);
            return arena.dupe([]const u8, &.{ interpreter, "-NoProfile", "-NonInteractive", "-File", path });
        },
        .go, .java, .kotlin, .csharp => return error.DriverIsPerUnit,
    }
}

/// Where the wrapper goes for a new unit.
pub fn wrapperPath(arena: Allocator, l: Lang, port_dir: []const u8, name: []const u8) ![]const u8 {
    return switch (l) {
        .python => std.fmt.allocPrint(arena, "{s}/python/{s}_zig.py", .{ port_dir, name }),
        .c => std.fmt.allocPrint(arena, "{s}/c/{s}_zig.h", .{ port_dir, name }),
        .js => std.fmt.allocPrint(arena, "{s}/js/{s}.zig.mjs", .{ port_dir, name }),
        .ruby => std.fmt.allocPrint(arena, "{s}/ruby/{s}_zig.rb", .{ port_dir, name }),
        .go => std.fmt.allocPrint(arena, "{s}/go/zigport/zigport.go", .{port_dir}),
        .java, .kotlin => std.fmt.allocPrint(arena, "{s}/java/zigport/ZigPort.java", .{port_dir}),
        .php => std.fmt.allocPrint(arena, "{s}/php/{s}_zig.php", .{ port_dir, name }),
        .csharp => @import("lang_csharp.zig").wrapperPath(arena, port_dir, name),
        .powershell => @import("lang_powershell.zig").wrapperPath(arena, port_dir, name),
    };
}

/// `std.fs.path.relative` from the folder of `from_file` to `to`, with `/`.
pub fn relFromFile(arena: Allocator, io: Io, env: *const std.process.Environ.Map, from_file: []const u8, to: []const u8) ![]const u8 {
    const cwd = try std.process.currentPathAlloc(io, arena);
    const from_dir = std.fs.path.dirname(from_file) orelse ".";
    const rel = try std.fs.path.relativeAlloc(arena, cwd, env, from_dir, to);
    return if (rel.len == 0) "." else rel;
}

fn jsonString(arena: Allocator, s: []const u8) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.encodeJsonString(s, .{}, &aw.writer);
    return aw.toOwnedSlice();
}

fn upperName(arena: Allocator, name: []const u8) ![]const u8 {
    return std.ascii.allocUpperString(arena, name);
}

fn functionList(arena: Allocator, u: unit_mod.Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeByte('[');
    for (u.functions, 0..) |f, i| {
        if (i > 0) try w.writeAll(", ");
        try std.json.Stringify.encodeJsonString(f.name, .{}, w);
    }
    try w.writeByte(']');
    return aw.toOwnedSlice();
}

/// {"f": [["a", "b"], 1], ...}: each function's parameter names in port
/// order and how many of them (the last ones) are keyword-only.
fn signatureList(arena: Allocator, u: unit_mod.Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeByte('{');
    for (u.functions, 0..) |f, i| {
        if (i > 0) try w.writeAll(", ");
        try std.json.Stringify.encodeJsonString(f.name, .{}, w);
        try w.writeAll(": [[");
        var kw: usize = 0;
        for (f.params, 0..) |p, j| {
            if (j > 0) try w.writeAll(", ");
            try std.json.Stringify.encodeJsonString(p.name, .{}, w);
            if (p.kind) |k| if (std.mem.eql(u8, k, "kw")) {
                kw += 1;
            };
        }
        try w.print("], {d}]", .{kw});
    }
    try w.writeByte('}');
    return aw.toOwnedSlice();
}

/// ["f", ...]: async functions (JS).
fn asyncList(arena: Allocator, u: unit_mod.Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    try aw.writer.writeByte('[');
    var n: usize = 0;
    for (u.functions) |f| if (f.awaits) {
        if (n > 0) try aw.writer.writeAll(", ");
        n += 1;
        try std.json.Stringify.encodeJsonString(f.name, .{}, &aw.writer);
    };
    try aw.writer.writeByte(']');
    return aw.toOwnedSlice();
}

/// A Ruby single-quoted string literal.
fn rubyQuote(arena: Allocator, s: []const u8) ![]const u8 {
    const a = try std.mem.replaceOwned(u8, arena, s, "\\", "\\\\");
    return std.fmt.allocPrint(arena, "'{s}'", .{try std.mem.replaceOwned(u8, arena, a, "'", "\\'")});
}

/// {"f": [null, "8"], "Stack.new": [...], "Stack#push": [...]}: per callable,
/// each parameter's literal default (null: required, or not a literal).
/// Every callable is listed, so wrappers also know its parameter count.
fn defaultsList(arena: Allocator, u: unit_mod.Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeByte('{');
    var n: usize = 0;
    const One = struct {
        fn put(wr: *Io.Writer, count: *usize, key: []const u8, params: []const unit_mod.Param) !void {
            if (count.* > 0) try wr.writeAll(", ");
            count.* += 1;
            try std.json.Stringify.encodeJsonString(key, .{}, wr);
            try wr.writeAll(": [");
            for (params, 0..) |p, i| {
                if (i > 0) try wr.writeAll(", ");
                if (p.default) |d| try std.json.Stringify.encodeJsonString(d, .{}, wr) else try wr.writeAll(if (p.optional) "\"\\u0000\"" else "null");
            }
            try wr.writeByte(']');
        }
    };
    for (u.functions) |f| {
        if (unit_mod.isClass(f)) {
            try One.put(w, &n, try std.fmt.allocPrint(arena, "{s}.new", .{f.name}), f.params);
            for (f.methods) |m| try One.put(w, &n, try std.fmt.allocPrint(arena, "{s}#{s}", .{ f.name, m.name }), m.params);
        } else try One.put(w, &n, f.name, f.params);
    }
    try w.writeByte('}');
    return aw.toOwnedSlice();
}

/// {"Stack": "Mod::Stack", ...}: ported classes and the original's full name.
fn classOwners(arena: Allocator, u: unit_mod.Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    try aw.writer.writeByte('{');
    var n: usize = 0;
    for (u.functions) |f| if (unit_mod.isClass(f)) {
        if (n > 0) try aw.writer.writeAll(", ");
        n += 1;
        try std.json.Stringify.encodeJsonString(f.name, .{}, &aw.writer);
        try aw.writer.writeAll(": ");
        try std.json.Stringify.encodeJsonString(f.owner orelse f.name, .{}, &aw.writer);
    };
    try aw.writer.writeByte('}');
    return aw.toOwnedSlice();
}

/// {"Stack": ["push", "pop"], ...}: ported classes and their methods.
fn classList(arena: Allocator, u: unit_mod.Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeByte('{');
    var n: usize = 0;
    for (u.functions) |f| {
        if (!unit_mod.isClass(f)) continue;
        if (n > 0) try w.writeAll(", ");
        n += 1;
        try std.json.Stringify.encodeJsonString(f.name, .{}, w);
        try w.writeAll(": [");
        for (f.methods, 0..) |m, i| {
            if (i > 0) try w.writeAll(", ");
            try std.json.Stringify.encodeJsonString(m.name, .{}, w);
        }
        try w.writeByte(']');
    }
    try w.writeByte('}');
    return aw.toOwnedSlice();
}

/// [["RgbToHsvBatch", "rgb_to_hsv", 0], ...]: class, function, position.
fn batchList(arena: Allocator, u: unit_mod.Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeByte('[');
    var n: usize = 0;
    for (u.batches) |b| {
        const ix = unit_mod.batchParam(u, b) orelse continue;
        if (n > 0) try w.writeAll(", ");
        n += 1;
        try w.writeByte('[');
        try std.json.Stringify.encodeJsonString(try unit_mod.batchClassName(arena, b.@"fn"), .{}, w);
        try w.writeAll(", ");
        try std.json.Stringify.encodeJsonString(b.@"fn", .{}, w);
        try w.print(", {d}]", .{ix.param_index});
    }
    try w.writeByte(']');
    return aw.toOwnedSlice();
}

fn replaceAll(arena: Allocator, text: []const u8, pairs: []const [2][]const u8) ![]u8 {
    var s: []u8 = try arena.dupe(u8, text);
    for (pairs) |p| s = try std.mem.replaceOwned(u8, arena, s, p[0], p[1]);
    return s;
}

/// Writes the caller-facing wrapper of a unit.
pub fn writeWrapper(arena: Allocator, io: Io, env: *const std.process.Environ.Map, l: Lang, u: unit_mod.Unit) !void {
    return writeWrapperWith(arena, io, env, l, u, null);
}

/// `lib_dir`: folder of the built library (default: the port's zig-out).
pub fn writeWrapperWith(arena: Allocator, io: Io, env: *const std.process.Environ.Map, l: Lang, u: unit_mod.Unit, lib_dir_override: ?[]const u8) !void {
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(u.wrapper)) |d| try cwd.createDirPath(io, d);
    const lib_dir = lib_dir_override orelse try std.fs.path.join(arena, &.{ u.port_dir, "zig-out", if (l == .js) "bin" else "lib" });
    // JS: the Node-API addon. A package keeps one per platform in
    // napi/<platform>-<arch>/ next to the wasm module (package --napi).
    const napi_dir = if (lib_dir_override) |d| try std.fs.path.join(arena, &.{ d, "napi" }) else try std.fs.path.join(arena, &.{ u.port_dir, "zig-out", "lib" });
    const pairs = [_][2][]const u8{
        .{ "__UNITENV__", try upperName(arena, u.name) },
        .{ "__UNIT__", u.name },
        .{ "__FUNCTIONS__", try functionList(arena, u) },
        .{ "__SIGNATURES__", try signatureList(arena, u) },
        .{ "__CLASSES__", try classList(arena, u) },
        .{ "__CLASS_OWNERS__", try classOwners(arena, u) },
        .{ "__DEFAULTS__", try defaultsList(arena, u) },
        .{ "__DEFAULTS_Q__", try rubyQuote(arena, try defaultsList(arena, u)) },
        .{ "__CLASSES_Q__", try rubyQuote(arena, try classList(arena, u)) },
        .{ "__CLASS_OWNERS_Q__", try rubyQuote(arena, try classOwners(arena, u)) },
        .{ "__ASYNC__", try asyncList(arena, u) },
        .{ "__BATCHES__", try batchList(arena, u) },
        .{ "__SOURCE_REL__", try jsonString(arena, try relFromFile(arena, io, env, u.wrapper, u.source)) },
        .{ "__LIB_DIR_REL__", try jsonString(arena, try relFromFile(arena, io, env, u.wrapper, lib_dir)) },
        .{ "__LIB_BASE__", u.lib_base },
        .{ "__MODULE__", u.module orelse u.name },
        .{ "__NAPI_DIR_REL__", try jsonString(arena, try relFromFile(arena, io, env, u.wrapper, napi_dir)) },
        .{ "__NAPI_PER_PLATFORM__", if (lib_dir_override != null) "true" else "false" },
    };
    const text: []const u8 = switch (l) {
        .python => try std.mem.concat(arena, u8, &.{ python_codec, try replaceAll(arena, python_wrapper, &pairs) }),
        .js => try std.mem.concat(arena, u8, &.{ js_codec, try std.mem.replaceOwned(u8, arena, try replaceAll(arena, js_wrapper, &pairs), "__EXPORTS__", try jsExports(arena, u)) }),
        .ruby => try std.mem.concat(arena, u8, &.{ ruby_codec, try replaceAll(arena, ruby_wrapper, &pairs) }),
        .c => try cHeader(arena, u),
        .go => try replaceAll(arena, go_wrapper, &pairs),
        .java, .kotlin => try replaceAll(arena, java_wrapper, &pairs),
        .php => try phpWrapper(arena, io, env, u, lib_dir),
        .csharp => try @import("lang_csharp.zig").wrapperSource(arena, u, cwd.realPathFileAlloc(io, lib_dir, arena) catch try std.fs.path.resolve(arena, &.{ try cwd.realPathFileAlloc(io, ".", arena), lib_dir })),
        .powershell => try @import("lang_powershell.zig").wrapperSource(arena, u, cwd.realPathFileAlloc(io, lib_dir, arena) catch try std.fs.path.resolve(arena, &.{ try cwd.realPathFileAlloc(io, ".", arena), lib_dir })),
    };
    try cwd.writeFile(io, .{ .sub_path = u.wrapper, .data = text });
}

/// PowerShell single-quoted string literal.
fn psString(arena: Allocator, s: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "'{s}'", .{try std.mem.replaceOwned(u8, arena, s, "'", "''")});
}

/// PHP single-quoted string literal.
fn phpString(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    for (s) |c| {
        if (c == '\\' or c == '\'') try out.append(arena, '\\');
        try out.append(arena, c);
    }
    try out.append(arena, '\'');
    return out.toOwnedSlice(arena);
}

/// PHP: the wrapper redeclares the original functions in the original
/// namespace (conditionally, so it can require the original instead).
fn phpWrapper(arena: Allocator, io: Io, env: *const std.process.Environ.Map, u: unit_mod.Unit, lib_dir: []const u8) ![]const u8 {
    const ns = u.module orelse "";
    const port = try std.fmt.allocPrint(arena, "ZaPort_{s}", .{u.name});
    const codec_name = try std.fmt.allocPrint(arena, "ZaCodec_{s}", .{u.name});
    const err_name = try std.fmt.allocPrint(arena, "ZaPortError_{s}", .{u.name});
    const batch_name = try std.fmt.allocPrint(arena, "ZaBatch_{s}", .{u.name});
    const prefix = try phpString(arena, try std.fmt.allocPrint(arena, "\\{s}{s}", .{ ns, if (ns.len > 0) "\\" else "" }));
    var funcs: Io.Writer.Allocating = .init(arena);
    for (u.functions, 0..) |f, i| {
        try funcs.writer.print("    function {s}(", .{f.name});
        for (f.params, 0..) |p, k| {
            if (k > 0) try funcs.writer.writeAll(", ");
            try funcs.writer.writeAll(p.ctype orelse try std.fmt.allocPrint(arena, "${s}", .{p.name}));
        }
        const ret = f.creturns orelse "";
        try funcs.writer.writeAll(")");
        if (ret.len > 0) try funcs.writer.print(": {s}", .{ret});
        const is_void = std.mem.eql(u8, ret, "void");
        try funcs.writer.print("\n    {{\n        {s}{s}::call({d}, [", .{ if (is_void) "" else "return ", port, i });
        for (f.params, 0..) |p, k| {
            if (k > 0) try funcs.writer.writeAll(", ");
            try funcs.writer.print("${s}", .{p.name});
        }
        try funcs.writer.writeAll("]);\n    }\n\n");
    }
    var classes: Io.Writer.Allocating = .init(arena);
    for (u.batches) |b| {
        const ix = unit_mod.batchParam(u, b) orelse continue;
        try classes.writer.print("final class {s} extends {s}\n{{\n    const FN = {s};\n    const ID = {d};\n    const PARAM = {d};\n}}\n\n", .{ try unit_mod.batchClassName(arena, b.@"fn"), batch_name, try phpString(arena, b.@"fn"), ix.fn_index, ix.param_index });
    }
    const pairs = [_][2][]const u8{
        .{ "__UNITENV__", try upperName(arena, u.name) },
        .{ "__UNIT__", u.name },
        .{ "__FUNCTIONS__", try functionList(arena, u) },
        .{ "__BATCHES__", try batchList(arena, u) },
        .{ "__SOURCE_NAME__", std.fs.path.basename(u.source) },
        .{ "__SOURCE_REL__", try phpString(arena, try relFromFile(arena, io, env, u.wrapper, u.source)) },
        .{ "__LIB_DIR_REL__", try phpString(arena, try relFromFile(arena, io, env, u.wrapper, lib_dir)) },
        .{ "__LIB_BASE__", u.lib_base },
        .{ "__NS_PREFIX__", prefix },
        .{ "__PORT__", port },
        .{ "__CODEC__", codec_name },
        .{ "__ERROR_SHORT__", err_name },
        .{ "__ERROR__", err_name },
        .{ "__BATCH_CLASSES__", classes.written() },
        .{ "__BATCH__", batch_name },
        .{ "__FUNCS__", funcs.written() },
    };
    const head = if (ns.len > 0) try std.fmt.allocPrint(arena, "<?php\n\nnamespace {s};\n\n", .{ns}) else "<?php\n\n";
    const codec = try std.mem.replaceOwned(u8, arena, php_codec, "__CODEC__", codec_name);
    return std.mem.concat(arena, u8, &.{ head, codec, "\n", try replaceAll(arena, php_wrapper, &pairs) });
}

fn jsExports(arena: Allocator, u: unit_mod.Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    for (u.functions) |f| {
        if (unit_mod.isClass(f)) {
            try aw.writer.print("export const {s} = classProxy(", .{f.name});
            try std.json.Stringify.encodeJsonString(f.name, .{}, &aw.writer);
            try aw.writer.writeAll(", null);\n");
            continue;
        }
        try aw.writer.print("export {s}function {s}(...args) {{ return __zaCallPort(", .{ if (f.awaits) "async " else "", f.name });
        try std.json.Stringify.encodeJsonString(f.name, .{}, &aw.writer);
        try aw.writer.writeAll(", args); }\n");
    }
    for (u.batches) |b| {
        const ix = unit_mod.batchParam(u, b) orelse continue;
        const cls = try unit_mod.batchClassName(arena, b.@"fn");
        try aw.writer.print("export const {s} = batchClass(\"{s}\", ", .{ cls, cls });
        try std.json.Stringify.encodeJsonString(b.@"fn", .{}, &aw.writer);
        try aw.writer.print(", {d}, null);\n", .{ix.param_index});
    }
    return aw.toOwnedSlice();
}

/// C units: the port exports the original symbols, so the "wrapper" is a
/// header with the same prototypes, for linking the port instead.
fn cHeader(arena: Allocator, u: unit_mod.Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print(
        \\/* Generated by zig-anything for unit "{s}". Prototypes exported by the
        \\ * Zig port (lib{s}); link it instead of {s}. */
        \\#pragma once
        \\#include <stdbool.h>
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\
    , .{ u.name, u.lib_base, u.source });
    for (u.functions) |f| {
        try w.print("{s} {s}(", .{ f.creturns orelse "int", f.name });
        if (f.params.len == 0) try w.writeAll("void");
        for (f.params, 0..) |p, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{s} {s}", .{ p.ctype orelse "int", p.name });
        }
        try w.writeAll(");\n");
    }
    return aw.toOwnedSlice();
}

// ------------------------------------------------------------ enable/disable

fn markers(arena: Allocator, l: Lang, name: []const u8) !struct { start: []const u8, end: []const u8 } {
    const c = switch (l) {
        .python, .ruby, .powershell => "#",
        else => "//",
    };
    return .{
        .start = try std.fmt.allocPrint(arena, "{s} >>> zig-anything:{s} >>>", .{ c, name }),
        .end = try std.fmt.allocPrint(arena, "{s} <<< zig-anything:{s} <<<", .{ c, name }),
    };
}

pub fn supportsEnable(l: Lang) bool {
    return l == .python or l == .js or l == .ruby or l == .powershell;
}

pub fn isEnabled(arena: Allocator, io: Io, l: Lang, u: unit_mod.Unit) !bool {
    const m = try markers(arena, l, u.name);
    const text = try Io.Dir.cwd().readFileAlloc(io, u.source, arena, .limited(512 << 20));
    return std.mem.indexOf(u8, text, m.start) != null;
}

/// Appends one marked block to the original source that rebinds the ported
/// functions to the wrapper. Load failures keep the original functions.
pub fn enable(arena: Allocator, io: Io, env: *const std.process.Environ.Map, l: Lang, u: unit_mod.Unit) !void {
    const cwd = Io.Dir.cwd();
    const m = try markers(arena, l, u.name);
    const text = try cwd.readFileAlloc(io, u.source, arena, .limited(512 << 20));
    if (std.mem.indexOf(u8, text, m.start) != null) return error.AlreadyEnabled;
    const rel = try jsonString(arena, try relFromFile(arena, io, env, u.source, u.wrapper));
    const body = switch (l) {
        .python => try std.fmt.allocPrint(arena,
            \\# Generated by `zig-anything enable {[n]s}`. Remove with `zig-anything disable {[n]s}`.
            \\def _za_enable_{[n]s}():
            \\    import importlib.util, os, sys
            \\    if os.environ.get("ZIG_ANYTHING_IMPORTING"):
            \\        return
            \\    try:
            \\        path = os.path.join(os.path.dirname(os.path.abspath(__file__)), {[r]s})
            \\        spec = importlib.util.spec_from_file_location("_za_wrapper_{[n]s}", path)
            \\        mod = importlib.util.module_from_spec(spec)
            \\        spec.loader.exec_module(mod)
            \\        # sys.modules["_za_wrapper_{[n]s}"].refresh_config() re-reads the environment.
            \\        sys.modules[spec.name] = mod
            \\        mod.install(globals())
            \\    except Exception:
            \\        pass
            \\_za_enable_{[n]s}()
            \\del _za_enable_{[n]s}
            \\
        , .{ .n = u.name, .r = rel }),
        .js => try jsEnableBlock(arena, u, rel),
        .ruby => try std.fmt.allocPrint(arena,
            \\# Generated by `zig-anything enable {[n]s}`. Remove with `zig-anything disable {[n]s}`.
            \\unless ENV["ZIG_ANYTHING_IMPORTING"]
            \\  begin
            \\    require File.expand_path({[r]s}, __dir__)
            \\    ZigAnything_{[n]s}.install
            \\  rescue LoadError, StandardError
            \\  end
            \\end
            \\
        , .{ .n = u.name, .r = rel }),
        .powershell => try std.fmt.allocPrint(arena,
            \\# Generated by `zig-anything enable {[n]s}`. Remove with `zig-anything disable {[n]s}`.
            \\# The functions below replace the ones above with calls to the Zig port.
            \\if (-not $env:ZIG_ANYTHING_IMPORTING -and $env:ZIG_ANYTHING_UNIT_{[e]s} -ne 'original' -and $env:ZIG_ANYTHING_MODE -ne 'old') {{
            \\    . (Join-Path $PSScriptRoot {[r]s})
            \\}}
            \\
        , .{ .n = u.name, .r = try psString(arena, std.mem.trim(u8, rel, "\"")), .e = try std.ascii.allocUpperString(arena, u.name) }),
        else => return error.EnableNotSupported,
    };
    const sep: []const u8 = if (text.len > 0 and text[text.len - 1] != '\n') "\n\n" else "\n";
    const new = try std.mem.concat(arena, u8, &.{ text, sep, m.start, "\n", body, m.end, "\n" });
    try cwd.writeFile(io, .{ .sub_path = u.source, .data = new });
}

/// JS: `export function f` creates a mutable binding inside the module, and
/// importers see its current value. The block imports the wrapper and
/// reassigns each ported function to a wrapped version that still knows the
/// original (for old/shadow modes and fallback).
fn jsEnableBlock(arena: Allocator, u: unit_mod.Unit, rel_json: []const u8) ![]const u8 {
    for (u.functions) |f| {
        // `export function` and `export class` bindings can be reassigned.
        if (f.kind) |k| if (!std.mem.eql(u8, k, "function") and !std.mem.eql(u8, k, "class")) return error.NotRebindable;
    }
    // Import specifiers must start with ./ or ../
    const rel = std.mem.trim(u8, rel_json, "\"");
    const spec = if (std.mem.startsWith(u8, rel, ".")) rel else try std.fmt.allocPrint(arena, "./{s}", .{rel});
    var names: Io.Writer.Allocating = .init(arena);
    var assigns: Io.Writer.Allocating = .init(arena);
    for (u.functions, 0..) |f, i| {
        if (i > 0) try names.writer.writeAll(", ");
        try names.writer.writeAll(f.name);
        try assigns.writer.print("    // @ts-ignore\n    {s} = __za.{s};\n", .{ f.name, f.name });
    }
    return std.fmt.allocPrint(arena,
        \\// Generated by `zig-anything enable {[n]s}`. Remove with `zig-anything disable {[n]s}`.
        \\import {{ install as __za_install_{[n]s} }} from "{[w]s}";
        \\if (!globalThis.process?.env?.ZIG_ANYTHING_IMPORTING) {{
        \\  try {{
        \\    const __za = __za_install_{[n]s}({{ {[names]s} }});
        \\{[assigns]s}  }} catch {{}}
        \\}}
        \\
    , .{ .n = u.name, .w = spec, .names = names.written(), .assigns = assigns.written() });
}

/// Source text without the zig-anything block (what was recorded).
pub fn strippedSource(arena: Allocator, io: Io, l: Lang, u: unit_mod.Unit) ![]const u8 {
    const m = try markers(arena, l, u.name);
    const text = try Io.Dir.cwd().readFileAlloc(io, u.source, arena, .limited(512 << 20));
    const s = std.mem.indexOf(u8, text, m.start) orelse return text;
    const e_rel = std.mem.indexOf(u8, text[s..], m.end) orelse return text;
    var e = s + e_rel + m.end.len;
    if (e < text.len and text[e] == '\n') e += 1;
    var start = s;
    if (start >= 1 and text[start - 1] == '\n') start -= 1;
    if (start >= 2 and text[start - 1] == '\n' and text[start - 2] == '\n') start -= 1;
    return std.mem.concat(arena, u8, &.{ text[0..start], text[e..] });
}

/// Removes exactly the block that `enable` added.
pub fn disable(arena: Allocator, io: Io, l: Lang, u: unit_mod.Unit) !void {
    const cwd = Io.Dir.cwd();
    const m = try markers(arena, l, u.name);
    const text = try cwd.readFileAlloc(io, u.source, arena, .limited(512 << 20));
    const s = std.mem.indexOf(u8, text, m.start) orelse return error.NotEnabled;
    const e_rel = std.mem.indexOf(u8, text[s..], m.end) orelse return error.BrokenBlock;
    var e = s + e_rel + m.end.len;
    if (e < text.len and text[e] == '\n') e += 1;
    var start = s;
    // Also remove the blank line `enable` put in front.
    if (start >= 1 and text[start - 1] == '\n') start -= 1;
    if (start >= 1 and text[start - 1] == '\n' and start >= 2 and text[start - 2] == '\n') start -= 1;
    const new = try std.mem.concat(arena, u8, &.{ text[0..start], text[e..] });
    try cwd.writeFile(io, .{ .sub_path = u.source, .data = new });
}

test "detect languages" {
    try std.testing.expectEqual(Lang.python, Lang.detect("a/b.py").?);
    try std.testing.expectEqual(Lang.js, Lang.detect("x.ts").?);
    try std.testing.expectEqual(Lang.c, Lang.detect("x.c").?);
    try std.testing.expect(Lang.detect("x.txt") == null);
    try std.testing.expectEqual(Lang.js, Lang.fromName("typescript").?);
}
