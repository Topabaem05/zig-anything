//! Java units: public static methods of one class.
//!
//! Driver: zig-anything/units/<unit>/java/ (Driver.java, compiled with the
//! original and the wrapper into classes/). The caller-facing wrapper is
//! zig/<unit>/java/zigport/ZigPort.java, which calls the port through a
//! small JNI shim (libza_<unit>_jni) built with `zig cc` after `zig build`.
//!
//! Kotlin units reuse all of it: top-level functions of a .kt file compile
//! to static methods of `<package>.<File>Kt`, which the driver calls by
//! reflection like a Java class. The source is compiled with kotlinc
//! (cached by its hash) and runs with kotlin-stdlib on the class path.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const lang_mod = @import("lang.zig");
const scaffold = @import("scaffold.zig");
const unit_mod = @import("unit.zig");
const Unit = unit_mod.Unit;
const unitcmd = @import("unitcmd.zig");
const Ctx = unitcmd.Ctx;
const exec = @import("exec.zig");
const lang_go = @import("lang_go.zig");

pub const za_json = @embedFile("lang/java/ZaJson.java");
pub const jni_shim = @embedFile("lang/java/za_jni.c");

/// Java type -> generator dialect, or null when unsupported. Boxed types
/// may be null; `List<T>` and `Map<String, T>` hold non-null elements.
fn dialect(arena: Allocator, t_raw: []const u8) !?[]const u8 {
    const t = std.mem.trim(u8, t_raw, " \t\r\n");
    const boxed_types = [_][2][]const u8{
        .{ "Integer", "i32" },  .{ "Long", "i64" },  .{ "Short", "i16" },    .{ "Byte", "i8" },
        .{ "Double", "float" }, .{ "Float", "f32" }, .{ "Boolean", "bool" },
    };
    for (boxed_types) |b| if (std.mem.eql(u8, t, b[0]) or (std.mem.startsWith(u8, t, "java.lang.") and std.mem.eql(u8, t["java.lang.".len..], b[0]))) {
        return try std.fmt.allocPrint(arena, "{s}?", .{b[1]});
    };
    const bare = if (std.mem.startsWith(u8, t, "java.util.")) t["java.util.".len..] else t;
    if (std.mem.endsWith(u8, bare, ">")) {
        const lt = std.mem.indexOfScalar(u8, bare, '<') orelse return null;
        const raw = bare[0..lt];
        const args = bare[lt + 1 .. bare.len - 1];
        if (std.mem.eql(u8, raw, "List") or std.mem.eql(u8, raw, "ArrayList") or std.mem.eql(u8, raw, "Collection")) {
            const inner = try dialect(arena, args) orelse return null;
            return try std.fmt.allocPrint(arena, "list[{s}]", .{std.mem.trimEnd(u8, inner, "?")});
        }
        if (std.mem.eql(u8, raw, "Map") or std.mem.eql(u8, raw, "HashMap") or std.mem.eql(u8, raw, "LinkedHashMap")) {
            // Map<String, V>: split at the first top-level comma.
            var depth: usize = 0;
            for (args, 0..) |c, i| switch (c) {
                '<' => depth += 1,
                '>' => depth -|= 1,
                ',' => if (depth == 0) {
                    if (!std.mem.eql(u8, std.mem.trim(u8, args[0..i], " "), "String")) return null;
                    const inner = try dialect(arena, args[i + 1 ..]) orelse return null;
                    return try std.fmt.allocPrint(arena, "dict[str, {s}]", .{std.mem.trimEnd(u8, inner, "?")});
                },
                else => {},
            };
        }
        return null;
    }
    const simple = [_][2][]const u8{
        .{ "int", "i32" },      .{ "long", "i64" },  .{ "short", "i16" },    .{ "byte", "i8" },
        .{ "double", "float" }, .{ "float", "f32" }, .{ "boolean", "bool" }, .{ "String", "str" },
        .{ "void", "None" },
    };
    for (simple) |s| if (std.mem.eql(u8, t, s[0])) return s[1];
    if (std.mem.eql(u8, t, "byte[]")) return "bytes";
    if (std.mem.endsWith(u8, t, "[]")) {
        const inner = try dialect(arena, t[0 .. t.len - 2]) orelse return null;
        if (std.mem.eql(u8, inner, "None")) return null;
        return try std.fmt.allocPrint(arena, "list[{s}]", .{inner});
    }
    return null;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

pub fn analyzeText(arena: Allocator, path: []const u8, src: []const u8) ![]const u8 {
    const s = try lang_go.strip(arena, src);
    var pkg: ?[]const u8 = null;
    if (std.mem.indexOf(u8, s, "package ")) |p| {
        const semi = std.mem.indexOfScalarPos(u8, s, p, ';') orelse p;
        pkg = std.mem.trim(u8, s[p + "package ".len .. semi], " \t\r\n");
    }
    var class: []const u8 = std.fs.path.stem(path);
    if (std.mem.indexOf(u8, s, "class ")) |p| {
        var e = p + "class ".len;
        while (e < s.len and s[e] == ' ') e += 1;
        const b = e;
        while (e < s.len and isIdent(s[e])) e += 1;
        if (e > b) class = s[b..e];
    }
    const Param = struct { name: []const u8, type: []const u8, ctype: []const u8 };
    const Func = struct { name: []const u8, params: []const Param, returns: []const u8, creturns: []const u8, line: u32 };
    const Risk = struct { line: u32, kind: []const u8, detail: []const u8 };
    var funcs: std.ArrayList(Func) = .empty;
    var risks: std.ArrayList(Risk) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '{') depth += 1 else if (s[i] == '}') depth -|= 1;
        if (depth != 1) continue;
        const starts = std.mem.startsWith(u8, s[i..], "public static ") or std.mem.startsWith(u8, s[i..], "static public ");
        if (!starts or (i > 0 and isIdent(s[i - 1]))) continue;
        const line: u32 = @intCast(std.mem.count(u8, s[0..i], "\n") + 1);
        var k = i + "public static ".len;
        // Skip other modifiers.
        while (true) {
            while (k < s.len and s[k] == ' ') k += 1;
            var matched = false;
            for ([_][]const u8{ "final ", "synchronized ", "strictfp " }) |m| if (std.mem.startsWith(u8, s[k..], m)) {
                k += m.len;
                matched = true;
            };
            if (!matched) break;
        }
        const paren = std.mem.indexOfScalarPos(u8, s, k, '(') orelse continue;
        const eq = std.mem.indexOfScalarPos(u8, s, k, '=') orelse s.len;
        const semi = std.mem.indexOfScalarPos(u8, s, k, ';') orelse s.len;
        if (eq < paren or semi < paren) continue; // a field
        const head = std.mem.trim(u8, s[k..paren], " \t\r\n");
        var ns = head.len;
        while (ns > 0 and isIdent(head[ns - 1])) ns -= 1;
        const name = head[ns..];
        const rtype = std.mem.trim(u8, head[0..ns], " \t\r\n");
        if (name.len == 0 or rtype.len == 0) continue;
        if (std.mem.eql(u8, name, "main")) continue;
        const close = std.mem.indexOfScalarPos(u8, s, paren, ')') orelse continue;
        const rd = try dialect(arena, rtype) orelse {
            try risks.append(arena, .{ .line = line, .kind = "type", .detail = try std.fmt.allocPrint(arena, "{s}: unsupported return type '{s}'; skipped", .{ name, rtype }) });
            continue;
        };
        if (seen.contains(name)) {
            try risks.append(arena, .{ .line = line, .kind = "overload", .detail = try std.fmt.allocPrint(arena, "{s} is overloaded; only the first one is ported", .{name}) });
            continue;
        }
        var params: std.ArrayList(Param) = .empty;
        var ok = true;
        var it = std.mem.splitScalar(u8, s[paren + 1 .. close], ',');
        while (it.next()) |raw| {
            var p = std.mem.trim(u8, raw, " \t\r\n");
            if (p.len == 0) continue;
            if (std.mem.startsWith(u8, p, "final ")) p = std.mem.trim(u8, p["final ".len..], " ");
            var pe = p.len;
            while (pe > 0 and isIdent(p[pe - 1])) pe -= 1;
            const pname = p[pe..];
            const ptype = std.mem.trim(u8, p[0..pe], " \t");
            const pd = if (std.mem.indexOf(u8, ptype, "...") != null) null else try dialect(arena, ptype);
            if (pd == null or std.mem.eql(u8, pd.?, "None")) {
                try risks.append(arena, .{ .line = line, .kind = "type", .detail = try std.fmt.allocPrint(arena, "{s}: unsupported parameter type '{s}'; skipped", .{ name, ptype }) });
                ok = false;
                break;
            }
            try params.append(arena, .{ .name = pname, .type = pd.?, .ctype = ptype });
        }
        if (!ok) continue;
        try seen.put(arena, name, {});
        try funcs.append(arena, .{ .name = name, .params = params.items, .returns = rd, .creturns = rtype, .line = line });
    }
    const module = if (pkg) |p| try std.fmt.allocPrint(arena, "{s}.{s}", .{ p, class }) else class;
    var aw: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .schema = "zig-anything/analyze@1", .lang = "java", .source = path, .module = module, .functions = funcs.items, .risks = risks.items }, .{}, &aw.writer);
    return aw.toOwnedSlice();
}

pub fn analyze(ctx: Ctx, source: []const u8) ![]const u8 {
    const src = try Io.Dir.cwd().readFileAlloc(ctx.io, source, ctx.arena, .limited(64 << 20));
    if (std.mem.endsWith(u8, source, ".kt")) return analyzeKotlin(ctx.arena, source, src);
    return analyzeText(ctx.arena, source, src);
}

/// Kotlin type -> Java type, also for nullable (`Int?` -> Integer) and
/// collection (`List<Int>` -> java.util.List<Integer>) types.
fn kotlinToJavaFull(arena: Allocator, t: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.endsWith(u8, t, "?")) {
        const inner = t[0 .. t.len - 1];
        const box = [_][2][]const u8{ .{ "Int", "Integer" }, .{ "Long", "Long" }, .{ "Short", "Short" }, .{ "Byte", "Byte" }, .{ "Double", "Double" }, .{ "Float", "Float" }, .{ "Boolean", "Boolean" }, .{ "String", "String" } };
        for (box) |b| if (std.mem.eql(u8, inner, b[0])) return b[1];
        return null;
    }
    if (std.mem.endsWith(u8, t, ">")) {
        const lt = std.mem.indexOfScalar(u8, t, '<') orelse return null;
        const raw = t[0..lt];
        const args = t[lt + 1 .. t.len - 1];
        const elem = struct {
            fn f(a: Allocator, x: []const u8) !?[]const u8 {
                const box = [_][2][]const u8{ .{ "Int", "Integer" }, .{ "Long", "Long" }, .{ "Double", "Double" }, .{ "Boolean", "Boolean" }, .{ "String", "String" } };
                for (box) |b| if (std.mem.eql(u8, std.mem.trim(u8, x, " "), b[0])) return b[1];
                return kotlinToJavaFull(a, std.mem.trim(u8, x, " "));
            }
        }.f;
        if (std.mem.eql(u8, raw, "List") or std.mem.eql(u8, raw, "MutableList")) {
            const e = try elem(arena, args) orelse return null;
            return try std.fmt.allocPrint(arena, "java.util.List<{s}>", .{e});
        }
        if (std.mem.eql(u8, raw, "Map") or std.mem.eql(u8, raw, "MutableMap")) {
            const comma = std.mem.indexOfScalar(u8, args, ',') orelse return null;
            if (!std.mem.eql(u8, std.mem.trim(u8, args[0..comma], " "), "String")) return null;
            const v = try elem(arena, args[comma + 1 ..]) orelse return null;
            return try std.fmt.allocPrint(arena, "java.util.Map<String, {s}>", .{v});
        }
    }
    return kotlinToJava(t);
}

/// Kotlin type -> the Java type of the compiled static method, or null.
fn kotlinToJava(t: []const u8) ?[]const u8 {
    const table = [_][2][]const u8{
        .{ "Int", "int" },            .{ "Long", "long" },              .{ "Short", "short" },            .{ "Byte", "byte" },
        .{ "Double", "double" },      .{ "Float", "float" },            .{ "Boolean", "boolean" },        .{ "String", "String" },
        .{ "Unit", "void" },          .{ "IntArray", "int[]" },         .{ "LongArray", "long[]" },       .{ "DoubleArray", "double[]" },
        .{ "ByteArray", "byte[]" },   .{ "BooleanArray", "boolean[]" }, .{ "Array<String>", "String[]" }, .{ "FloatArray", "float[]" },
        .{ "ShortArray", "short[]" },
    };
    for (table) |e| if (std.mem.eql(u8, t, e[0])) return e[1];
    return null;
}

/// File facade class name: TextKit.kt -> TextKitKt, unless @file:JvmName.
fn kotlinFacade(arena: Allocator, path: []const u8, src: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, src, "@file:JvmName(\"")) |p| {
        const b = p + "@file:JvmName(\"".len;
        if (std.mem.indexOfScalarPos(u8, src, b, '"')) |e| return arena.dupe(u8, src[b..e]);
    }
    const stem = std.fs.path.stem(path);
    if (stem.len == 0) return "Kt";
    return std.fmt.allocPrint(arena, "{c}{s}Kt", .{ std.ascii.toUpper(stem[0]), stem[1..] });
}

pub fn analyzeKotlin(arena: Allocator, path: []const u8, src: []const u8) ![]const u8 {
    const s = try lang_go.strip(arena, src);
    var pkg: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, s, '\n');
    while (lines.next()) |l| {
        const t = std.mem.trim(u8, l, " \t\r");
        if (std.mem.startsWith(u8, t, "package ")) {
            pkg = std.mem.trim(u8, t["package ".len..], " ;");
            break;
        }
    }
    const Param = struct { name: []const u8, type: []const u8, ctype: []const u8 };
    const Func = struct { name: []const u8, params: []const Param, returns: []const u8, creturns: []const u8, line: u32 };
    const Risk = struct { line: u32, kind: []const u8, detail: []const u8 };
    var funcs: std.ArrayList(Func) = .empty;
    var risks: std.ArrayList(Risk) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '{') depth += 1 else if (s[i] == '}') depth -|= 1;
        if (depth != 0) continue;
        if (!std.mem.startsWith(u8, s[i..], "fun ") or (i > 0 and isIdent(s[i - 1]))) continue;
        // Modifiers on the same line before `fun`.
        const ls = if (std.mem.lastIndexOfScalar(u8, s[0..i], '\n')) |n| n + 1 else 0;
        const mods = std.mem.trim(u8, s[ls..i], " \t");
        const line: u32 = @intCast(std.mem.count(u8, s[0..i], "\n") + 1);
        if (std.mem.indexOf(u8, mods, "private") != null or std.mem.indexOf(u8, mods, "internal") != null) continue;
        if (std.mem.indexOf(u8, mods, "suspend") != null or std.mem.indexOf(u8, mods, "inline") != null or std.mem.indexOf(u8, mods, "operator") != null) {
            try risks.append(arena, .{ .line = line, .kind = "signature", .detail = try std.fmt.allocPrint(arena, "'{s}' function; skipped", .{mods}) });
            continue;
        }
        const k = i + "fun ".len;
        const paren = std.mem.indexOfScalarPos(u8, s, k, '(') orelse continue;
        const name = std.mem.trim(u8, s[k..paren], " \t");
        if (name.len == 0 or name[0] == '<' or std.mem.indexOfScalar(u8, name, '.') != null) {
            try risks.append(arena, .{ .line = line, .kind = "signature", .detail = try std.fmt.allocPrint(arena, "generic or extension function '{s}'; skipped", .{name}) });
            continue;
        }
        if (std.mem.eql(u8, name, "main")) continue;
        // Matching close paren (types like Array<String> have no parens).
        const close = std.mem.indexOfScalarPos(u8, s, paren, ')') orelse continue;
        // Return type: `): T {`, `): T =`, or nothing (Unit with a block).
        var j = close + 1;
        while (j < s.len and (s[j] == ' ' or s[j] == '\t')) j += 1;
        var rtype: []const u8 = "Unit";
        if (j < s.len and s[j] == ':') {
            const e = std.mem.indexOfAnyPos(u8, s, j + 1, "{=\n") orelse s.len;
            rtype = std.mem.trim(u8, s[j + 1 .. e], " \t\r");
        } else if (j < s.len and s[j] == '=') {
            try risks.append(arena, .{ .line = line, .kind = "type", .detail = try std.fmt.allocPrint(arena, "{s}: expression body without a declared return type; declare it to port", .{name}) });
            continue;
        }
        const jret = try kotlinToJavaFull(arena, rtype) orelse {
            try risks.append(arena, .{ .line = line, .kind = "type", .detail = try std.fmt.allocPrint(arena, "{s}: unsupported return type '{s}'; skipped", .{ name, rtype }) });
            continue;
        };
        if (seen.contains(name)) {
            try risks.append(arena, .{ .line = line, .kind = "overload", .detail = try std.fmt.allocPrint(arena, "{s} is overloaded; only the first one is ported", .{name}) });
            continue;
        }
        var params: std.ArrayList(Param) = .empty;
        var ok = true;
        // Split at top-level commas (Map<String, Int> has one inside).
        var parts: std.ArrayList([]const u8) = .empty;
        {
            const plist = s[paren + 1 .. close];
            var nest: usize = 0;
            var start: usize = 0;
            for (plist, 0..) |c, ci| switch (c) {
                '<', '(' => nest += 1,
                '>', ')' => nest -|= 1,
                ',' => if (nest == 0) {
                    try parts.append(arena, plist[start..ci]);
                    start = ci + 1;
                },
                else => {},
            };
            try parts.append(arena, plist[start..]);
        }
        for (parts.items) |raw| {
            const p = std.mem.trim(u8, raw, " \t\r\n");
            if (p.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, p, ':') orelse {
                ok = false;
                break;
            };
            if (std.mem.indexOfScalar(u8, p, '=') != null or std.mem.startsWith(u8, p, "vararg ")) {
                try risks.append(arena, .{ .line = line, .kind = "signature", .detail = try std.fmt.allocPrint(arena, "{s}: default or vararg parameter '{s}'; skipped", .{ name, p }) });
                ok = false;
                break;
            }
            const pname = std.mem.trim(u8, p[0..colon], " \t");
            const ptype = std.mem.trim(u8, p[colon + 1 ..], " \t");
            const jt = try kotlinToJavaFull(arena, ptype);
            var pd = if (jt) |x| try dialect(arena, x) else null;
            // String? is the one nullable type whose Java type looks the same.
            if (pd != null and std.mem.eql(u8, ptype, "String?")) pd = "str?";
            if (pd == null or std.mem.eql(u8, pd.?, "None")) {
                try risks.append(arena, .{ .line = line, .kind = "type", .detail = try std.fmt.allocPrint(arena, "{s}: unsupported parameter type '{s}'; skipped", .{ name, ptype }) });
                ok = false;
                break;
            }
            try params.append(arena, .{ .name = pname, .type = pd.?, .ctype = jt.? });
        }
        if (!ok) continue;
        try seen.put(arena, name, {});
        var rd = (try dialect(arena, jret)) orelse {
            try risks.append(arena, .{ .line = line, .kind = "type", .detail = try std.fmt.allocPrint(arena, "{s}: unsupported return type '{s}'; skipped", .{ name, rtype }) });
            continue;
        };
        if (std.mem.eql(u8, rtype, "String?")) rd = "str?";
        try funcs.append(arena, .{ .name = name, .params = params.items, .returns = rd, .creturns = jret, .line = line });
    }
    const facade = try kotlinFacade(arena, path, src);
    const module = if (pkg) |p| try std.fmt.allocPrint(arena, "{s}.{s}", .{ p, facade }) else facade;
    var aw: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .schema = "zig-anything/analyze@1", .lang = "kotlin", .source = path, .module = module, .functions = funcs.items, .risks = risks.items }, .{}, &aw.writer);
    return aw.toOwnedSlice();
}

// ------------------------------------------------------------ generation

fn boxed(t: []const u8) []const u8 {
    const table = [_][2][]const u8{ .{ "int", "Integer" }, .{ "long", "Long" }, .{ "short", "Short" }, .{ "byte", "Byte" }, .{ "double", "Double" }, .{ "float", "Float" }, .{ "boolean", "Boolean" } };
    for (table) |e| if (std.mem.eql(u8, t, e[0])) return e[1];
    return t;
}

fn jniLibName(arena: Allocator, u: Unit) ![]const u8 {
    const ext = if (builtin.os.tag == .macos) "dylib" else "so";
    return std.fmt.allocPrint(arena, "{s}/zig-out/lib/lib{s}_jni.{s}", .{ u.port_dir, u.lib_base, ext });
}

/// How a Java parameter crosses za_call_v (a Za setter call, and the extra
/// buffer bytes as a Java expression), or null for the JSON path.
fn javaTypedArg(arena: Allocator, t: []const u8, name: []const u8, i: usize) !?struct { set: []const u8, size: ?[]const u8 } {
    const prim = [_]struct { []const u8, []const u8 }{
        .{ "int", "i64" },    .{ "long", "i64" },  .{ "short", "i64" },    .{ "byte", "i64" },
        .{ "double", "f64" }, .{ "float", "f64" }, .{ "boolean", "bool" },
    };
    for (prim) |e| if (std.mem.eql(u8, t, e[0])) return .{ .set = try std.fmt.allocPrint(arena, ".{s}({d}, {s})", .{ e[1], i, name }), .size = null };
    for (prim) |e| if (std.mem.eql(u8, t, boxed(e[0]))) return .{ .set = try std.fmt.allocPrint(arena, ".{s}({d}, {s})", .{ e[1], i, name }), .size = null };
    const refs = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "String", "str", "2 * {s}.length() + 8" }, .{ "int[]", "ints", "8 * {s}.length + 8" },
        .{ "long[]", "longs", "8 * {s}.length + 8" }, .{ "double[]", "doubles", "8 * {s}.length + 8" },
    };
    for (refs) |e| if (std.mem.eql(u8, t, e[0])) {
        const sz = try std.mem.replaceOwned(u8, arena, e[2], "{s}", name);
        return .{ .set = try std.fmt.allocPrint(arena, ".{s}({d}, {s})", .{ e[1], i, name }), .size = try std.fmt.allocPrint(arena, "({s} == null ? 0 : {s})", .{ name, sz }) };
    };
    return null;
}

/// A null boxed argument crosses as null (as the JSON path sends it).
fn javaNullable(t: []const u8) bool {
    for ([_][]const u8{ "Integer", "Long", "Short", "Byte", "Double", "Float", "Boolean" }) |b| if (std.mem.eql(u8, t, b)) return true;
    return false;
}

/// Lines that return the decoded result `r` (an Object as call() gives it).
fn javaReturn(w: *Io.Writer, rt: []const u8, indent: []const u8) !void {
    if (std.mem.eql(u8, rt, "void")) return;
    if (std.mem.indexOfScalar(u8, rt, '<') != null) {
        try w.print("{s}@SuppressWarnings(\"unchecked\")\n{s}{s} v = ({s}) ZaJson.decode(r, new ZaJson.TypeRef<{s}>() {{}}.type);\n{s}return v;\n", .{ indent, indent, rt, rt, rt, indent });
    } else {
        try w.print("{s}return ({s}) ZaJson.decode(r, {s}.class);\n", .{ indent, boxed(rt), rt });
    }
}

/// The za_call_v part of a wrapper method (nothing when a parameter keeps
/// the JSON path). Code 3 falls through to the JSON call after it.
fn javaTypedBlock(arena: Allocator, w: *Io.Writer, f: unit_mod.Function, id: usize, rt: []const u8) !void {
    var sets: std.ArrayList(u8) = .empty;
    var sizes: std.ArrayList([]const u8) = .empty;
    for (f.params, 0..) |p, i| {
        const t = p.ctype orelse "int";
        const a = try javaTypedArg(arena, t, p.name, i) orelse return;
        if (javaNullable(t)) {
            try sets.print(arena, ";\n            if ({s} == null) zaZ.nul({d}); else zaZ{s}", .{ p.name, i, a.set });
        } else try sets.print(arena, ";\n            zaZ{s}", .{a.set});
        if (a.size) |z| try sizes.append(arena, z);
    }
    const data = if (sizes.items.len == 0) "0" else try std.mem.join(arena, " + ", sizes.items);
    try w.print("        if (TYPED) {{\n            Za zaZ = Za.begin({d}, {s}){s};\n            int zaRc = zaZ.call({d});\n", .{ f.params.len, data, sets.items, id });
    const ints = [_]struct { []const u8, []const u8 }{
        .{ "int", "Integer" }, .{ "long", "Long" }, .{ "short", "Short" }, .{ "byte", "Byte" },
    };
    for (ints) |e| {
        const prim = std.mem.eql(u8, rt, e[0]);
        if (prim or std.mem.eql(u8, rt, e[1])) {
            try w.print("            if (zaRc == 0 && zaZ.intIn({s}.MIN_VALUE, {s}.MAX_VALUE)) return ({s}) zaZ.a();\n", .{ e[1], e[1], e[0] });
            if (!prim) try w.writeAll("            if (zaRc == 0 && zaZ.tag() == 0) return null;\n");
        }
    }
    for ([_]struct { []const u8, []const u8 }{ .{ "double", "Double" }, .{ "float", "Float" } }) |e| {
        const prim = std.mem.eql(u8, rt, e[0]);
        if (prim or std.mem.eql(u8, rt, e[1])) {
            try w.print("            if (zaRc == 0 && zaZ.real()) return ({s}) zaZ.asReal();\n", .{e[0]});
            if (!prim) try w.writeAll("            if (zaRc == 0 && zaZ.tag() == 0) return null;\n");
        }
    }
    if (std.mem.eql(u8, rt, "boolean") or std.mem.eql(u8, rt, "Boolean")) {
        try w.writeAll("            if (zaRc == 0 && zaZ.tag() == 1) return zaZ.a() != 0;\n");
        if (rt[0] == 'B') try w.writeAll("            if (zaRc == 0 && zaZ.tag() == 0) return null;\n");
    }
    for ([_]struct { []const u8, []const u8 }{ .{ "int[]", "intsOut" }, .{ "long[]", "longsOut" }, .{ "double[]", "doublesOut" } }) |e| {
        if (std.mem.eql(u8, rt, e[0])) try w.print("            if (zaRc == 0) {{\n                {s} zaA = zaZ.{s}();\n                if (zaA != null) return zaA;\n            }}\n", .{ e[0], e[1] });
    }
    if (std.mem.eql(u8, rt, "String")) {
        try w.writeAll("            if (zaRc == 0 && zaZ.tag() == 5) return zaZ.string();\n            if (zaRc == 0 && zaZ.tag() == 0) return null;\n");
    }
    if (std.mem.eql(u8, rt, "void")) {
        try w.writeAll("            if (zaRc != 3) {\n                zaZ.value();\n                return;\n            }\n        }\n");
        return;
    }
    try w.writeAll("            if (zaRc != 3) {\n                Object r = zaZ.value();\n");
    try javaReturn(w, rt, "                ");
    try w.writeAll("            }\n        }\n");
}

fn wrapperSource(arena: Allocator, u: Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    for (u.functions, 0..) |f, fi| {
        const rt = f.creturns orelse "void";
        try w.print("\n    public static {s} {s}(", .{ rt, f.name });
        for (f.params, 0..) |p, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{s} {s}", .{ p.ctype orelse "int", p.name });
        }
        try w.writeAll(") {\n");
        try javaTypedBlock(arena, w, f, fi, rt);
        try w.print("        Object r = call({d}, \"{s}\", new Object[] {{", .{ fi, f.name });
        for (f.params, 0..) |p, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(p.name);
        }
        try w.writeAll("});\n");
        // Generic results keep their element types through a type token.
        try javaReturn(w, rt, "        ");
        try w.writeAll("    }\n");
    }
    var names: Io.Writer.Allocating = .init(arena);
    for (u.functions, 0..) |f, i| {
        if (i > 0) try names.writer.writeAll(", ");
        try std.json.Stringify.encodeJsonString(f.name, .{}, &names.writer);
    }
    var s = try std.mem.replaceOwned(u8, arena, lang_mod.java_wrapper, "__FUNCS__", aw.written());
    s = try std.mem.replaceOwned(u8, arena, s, "__NAMES__", names.written());
    var lit: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.encodeJsonString(try jniLibName(arena, u), .{}, &lit.writer);
    s = try std.mem.replaceOwned(u8, arena, s, "__JNI_LIB__", lit.written());
    s = try std.mem.replaceOwned(u8, arena, s, "__UNITENV__", try std.ascii.allocUpperString(arena, u.name));
    return std.mem.replaceOwned(u8, arena, s, "__UNIT__", u.name);
}

fn write(ctx: Ctx, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try Io.Dir.cwd().createDirPath(ctx.io, d);
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data });
}

fn driverDir(arena: Allocator, u: Unit) ![]const u8 {
    return std.fs.path.join(arena, &.{ unit_mod.root_dir, "units", u.name, "java" });
}

pub fn writeDriver(ctx: Ctx, u: Unit) !void {
    const d = try driverDir(ctx.arena, u);
    try write(ctx, try std.fs.path.join(ctx.arena, &.{ d, "Driver.java" }), lang_mod.java_driver);
    const wdir = std.fs.path.dirname(u.wrapper).?;
    try write(ctx, u.wrapper, try wrapperSource(ctx.arena, u));
    try write(ctx, try std.fs.path.join(ctx.arena, &.{ wdir, "ZaJson.java" }), za_json);
    var shim = try std.mem.replaceOwned(u8, ctx.arena, jni_shim, "__UNIT__", u.name);
    shim = try std.mem.replaceOwned(u8, ctx.arena, shim, "__LIB_BASE__", u.lib_base);
    try write(ctx, try std.fs.path.join(ctx.arena, &.{ u.port_dir, "java", "za_jni.c" }), shim);
}

fn run(ctx: Ctx, argv: []const []const u8, what: []const u8) !void {
    const r = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = argv }) catch |e| switch (e) {
        error.CommandNotFound => {
            const hint: []const u8 = if (std.mem.endsWith(u8, argv[0], "kotlinc")) "put kotlinc on PATH or set KOTLIN_HOME" else "install a JDK 21+";
            try ctx.err.print("error: cannot run {s} ({s})\n", .{ argv[0], hint });
            return error.Reported;
        },
        else => return e,
    };
    if (!r.ok()) {
        try ctx.err.print("error: {s} failed\n{s}\n", .{ what, r.stderr });
        return error.Reported;
    }
}

/// kotlin-stdlib.jar: $KOTLIN_HOME/lib, else next to kotlinc on PATH.
fn kotlinStdlib(ctx: Ctx) ![]const u8 {
    if (ctx.env.get("KOTLIN_HOME")) |h| if (h.len > 0) return std.fs.path.join(ctx.arena, &.{ h, "lib", "kotlin-stdlib.jar" });
    const path = ctx.env.get("PATH") orelse "";
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir| {
        const k = try std.fs.path.join(ctx.arena, &.{ dir, "kotlinc" });
        const real = Io.Dir.cwd().realPathFileAlloc(ctx.io, k, ctx.arena) catch continue;
        const home = std.fs.path.dirname(std.fs.path.dirname(real) orelse continue) orelse continue;
        return std.fs.path.join(ctx.arena, &.{ home, "lib", "kotlin-stdlib.jar" });
    }
    try ctx.err.writeAll("error: cannot find kotlinc (put it on PATH or set KOTLIN_HOME)\n");
    return error.Reported;
}

/// $KOTLIN_HOME/bin/kotlinc when set, else kotlinc from PATH.
fn kotlinc(ctx: Ctx) ![]const u8 {
    if (ctx.env.get("KOTLIN_HOME")) |h| if (h.len > 0) return std.fs.path.join(ctx.arena, &.{ h, "bin", "kotlinc" });
    return "kotlinc";
}

/// Compiles the Kotlin original into `classes` unless that build is of the
/// same source (kotlinc takes seconds).
fn compileKotlin(ctx: Ctx, u: Unit, classes: []const u8) !void {
    const sha = try unit_mod.sha256File(ctx.arena, ctx.io, u.source);
    const stamp = try std.fs.path.join(ctx.arena, &.{ classes, ".kotlin-source.sha256" });
    if (Io.Dir.cwd().readFileAlloc(ctx.io, stamp, ctx.arena, .limited(128))) |old| {
        if (std.mem.eql(u8, old, sha)) return;
    } else |_| {}
    try run(ctx, &.{ try kotlinc(ctx), "-nowarn", u.source, "-d", classes }, "kotlinc");
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = stamp, .data = sha });
}

/// Compiles the driver, the wrapper and the original into classes/.
pub fn driverArgv(ctx: Ctx, u: Unit) ![]const []const u8 {
    const d = try driverDir(ctx.arena, u);
    const classes = try std.fs.path.join(ctx.arena, &.{ d, "classes" });
    const wdir = std.fs.path.dirname(u.wrapper).?;
    if (std.mem.eql(u8, u.lang, "kotlin")) {
        try Io.Dir.cwd().createDirPath(ctx.io, classes);
        try compileKotlin(ctx, u, classes);
        const cp = try std.fmt.allocPrint(ctx.arena, "{s}:{s}", .{ classes, try kotlinStdlib(ctx) });
        try run(ctx, &.{
            "javac",                                                 "-nowarn",                                                  "-encoding", "UTF-8", "-cp", cp, "-d", classes,
            try std.fs.path.join(ctx.arena, &.{ d, "Driver.java" }), try std.fs.path.join(ctx.arena, &.{ wdir, "ZaJson.java" }), u.wrapper,
        }, "javac");
        return ctx.arena.dupe([]const u8, &.{ "java", "-Dfile.encoding=UTF-8", "-cp", cp, "Driver" });
    }
    try run(ctx, &.{
        "javac",                                                 "-nowarn",                                                  "-encoding", "UTF-8",  "-d", classes,
        try std.fs.path.join(ctx.arena, &.{ d, "Driver.java" }), try std.fs.path.join(ctx.arena, &.{ wdir, "ZaJson.java" }), u.wrapper,   u.source,
    }, "javac");
    return ctx.arena.dupe([]const u8, &.{ "java", "-Dfile.encoding=UTF-8", "-cp", classes, "Driver" });
}

fn javaHome(ctx: Ctx) ![]const u8 {
    if (ctx.env.get("JAVA_HOME")) |h| if (h.len > 0) return h;
    const r = try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ "java", "-XshowSettings:properties", "-version" } });
    var it = std.mem.splitScalar(u8, r.stderr, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \r");
        if (std.mem.startsWith(u8, t, "java.home = ")) return t["java.home = ".len..];
    }
    try ctx.err.writeAll("error: cannot find the JDK (set JAVA_HOME)\n");
    return error.Reported;
}

/// After `zig build`: build the JNI shim next to the port library.
pub fn afterBuild(ctx: Ctx, u: Unit) !void {
    const jh = try javaHome(ctx);
    const os_dir = if (builtin.os.tag == .macos) "darwin" else "linux";
    const lib = try scaffold.libPath(ctx.arena, u, .native);
    const lib_dir_abs = try Io.Dir.cwd().realPathFileAlloc(ctx.io, std.fs.path.dirname(lib).?, ctx.arena);
    try run(ctx, &.{
        unitcmd.zigExe(ctx.env),                                             "cc",                                                                    "-shared",                                                             "-fPIC",                                                    "-O2",
        try std.fmt.allocPrint(ctx.arena, "-I{s}/include", .{jh}),           try std.fmt.allocPrint(ctx.arena, "-I{s}/include/{s}", .{ jh, os_dir }), try std.fs.path.join(ctx.arena, &.{ u.port_dir, "java", "za_jni.c" }), try std.fmt.allocPrint(ctx.arena, "-L{s}", .{lib_dir_abs}), try std.fmt.allocPrint(ctx.arena, "-l{s}", .{u.lib_base}),
        try std.fmt.allocPrint(ctx.arena, "-Wl,-rpath,{s}", .{lib_dir_abs}), "-o",                                                                    try jniLibName(ctx.arena, u),
    }, "building the JNI shim");
}

test "java analysis" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try analyzeText(a, "TextOps.java",
        \\package demo.text;
        \\/** public static int fake(int x) { */
        \\public class TextOps {
        \\    public static final int LIMIT = 3;
        \\    public static int floorMod(int a, final int b) { return Math.floorMod(a, b); }
        \\    public static int[] cumsum(int[] xs) { return xs; }
        \\    static int hidden(int x) { return x; }
        \\    public static java.util.List<String> list(String s) { return null; }
        \\    public static void main(String[] args) {}
        \\    public static String twice(String s) { return s + s; }
        \\}
    );
    const R = struct { module: []const u8, functions: []const struct { name: []const u8, returns: []const u8, creturns: []const u8 } };
    const r = try std.json.parseFromSliceLeaky(R, a, json, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("demo.text.TextOps", r.module);
    try std.testing.expectEqual(@as(usize, 4), r.functions.len);
    try std.testing.expectEqualStrings("floorMod", r.functions[0].name);
    try std.testing.expectEqualStrings("list[i32]", r.functions[1].returns);
    try std.testing.expectEqualStrings("list", r.functions[2].name);
    try std.testing.expectEqualStrings("list[str]", r.functions[2].returns);
    try std.testing.expectEqualStrings("twice", r.functions[3].name);
}
