//! Java units: public static methods of one class.
//!
//! Driver: zig-anything/units/<unit>/java/ (Driver.java, compiled with the
//! original and the wrapper into classes/). The caller-facing wrapper is
//! zig/<unit>/java/zigport/ZigPort.java, which calls the port through a
//! small JNI shim (libza_<unit>_jni) built with `zig cc` after `zig build`.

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

fn dialect(arena: Allocator, t: []const u8) !?[]const u8 {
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
    return analyzeText(ctx.arena, source, src);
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
        try w.print(") {{\n        Object r = call({d}, \"{s}\", new Object[] {{", .{ fi, f.name });
        for (f.params, 0..) |p, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(p.name);
        }
        try w.writeAll("});\n");
        if (std.mem.eql(u8, rt, "void")) {
            try w.writeAll("    }\n");
        } else {
            try w.print("        return ({s}) ZaJson.decode(r, {s}.class);\n    }}\n", .{ boxed(rt), rt });
        }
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
            try ctx.err.print("error: cannot run {s} (install a JDK 21+)\n", .{argv[0]});
            return error.Reported;
        },
        else => return e,
    };
    if (!r.ok()) {
        try ctx.err.print("error: {s} failed\n{s}\n", .{ what, r.stderr });
        return error.Reported;
    }
}

/// Compiles the driver, the wrapper and the original into classes/.
pub fn driverArgv(ctx: Ctx, u: Unit) ![]const []const u8 {
    const d = try driverDir(ctx.arena, u);
    const classes = try std.fs.path.join(ctx.arena, &.{ d, "classes" });
    const wdir = std.fs.path.dirname(u.wrapper).?;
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
    try std.testing.expectEqual(@as(usize, 3), r.functions.len);
    try std.testing.expectEqualStrings("floorMod", r.functions[0].name);
    try std.testing.expectEqualStrings("list[i32]", r.functions[1].returns);
    try std.testing.expectEqualStrings("twice", r.functions[2].name);
}
