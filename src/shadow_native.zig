//! `zig-anything shadow` for Go, Java/Kotlin and C: a drop-in with the
//! original's API whose every call runs the original and the Zig port,
//! logs a mismatch, and returns the original's result (or error, panic,
//! exception).
//!
//!   Go       zig/<unit>/go/zigshadow/  package zigshadow, the original's
//!            types; imports the original package and zigport
//!   Java     zig/<unit>/java/shadow/<Class>Shadow.java, in the original's
//!            package; calls the original class and zigport.ZigPort
//!   C        zig/<unit>/c/<unit>_shadow.c with the original names, plus
//!            <unit>_shadow.flags: compile the original with them (its
//!            functions become za_orig_*); the port is dlopen'ed

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const unit_mod = @import("unit.zig");
const Unit = unit_mod.Unit;
const unitcmd = @import("unitcmd.zig");
const Ctx = unitcmd.Ctx;
const scaffold = @import("scaffold.zig");
const lang_mod = @import("lang.zig");

fn write(ctx: Ctx, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try Io.Dir.cwd().createDirPath(ctx.io, d);
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data });
}

// ------------------------------------------------------------ Go

/// Struct type names declared in the Go source.
fn goStructs(arena: Allocator, src: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |l0| {
        const l = std.mem.trim(u8, l0, " \t\r");
        if (!std.mem.startsWith(u8, l, "type ")) continue;
        var t = std.mem.tokenizeAny(u8, l[5..], " \t");
        const name = t.next() orelse continue;
        const kind = t.next() orelse continue;
        if (std.mem.eql(u8, kind, "struct") or std.mem.startsWith(u8, kind, "struct{")) try out.append(arena, name);
    }
    return out.items;
}

/// `ty` with every whole-word struct name qualified by `pkg.`.
fn qualify(arena: Allocator, ty: []const u8, structs: []const []const u8, pkg: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < ty.len) {
        if (std.ascii.isAlphabetic(ty[i]) or ty[i] == '_') {
            var j = i;
            while (j < ty.len and (std.ascii.isAlphanumeric(ty[j]) or ty[j] == '_')) j += 1;
            const word = ty[i..j];
            var hit = false;
            for (structs) |s| if (std.mem.eql(u8, s, word)) {
                hit = true;
            };
            if (hit and (i == 0 or ty[i - 1] != '.')) try out.print(arena, "{s}.", .{pkg});
            try out.appendSlice(arena, word);
            i = j;
        } else {
            try out.append(arena, ty[i]);
            i += 1;
        }
    }
    return out.items;
}

/// The module path and root of the go.mod above `dir` (absolute).
fn goModule(ctx: Ctx, dir_abs: []const u8) !?struct { path: []const u8, root: []const u8 } {
    var d: []const u8 = dir_abs;
    while (true) {
        const gm = try std.fs.path.join(ctx.arena, &.{ d, "go.mod" });
        if (Io.Dir.cwd().readFileAlloc(ctx.io, gm, ctx.arena, .limited(1 << 20))) |text| {
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |l| {
                const t = std.mem.trim(u8, l, " \t\r");
                if (std.mem.startsWith(u8, t, "module ")) return .{ .path = std.mem.trim(u8, t[7..], " \t\""), .root = d };
            }
        } else |_| {}
        d = std.fs.path.dirname(d) orelse return null;
    }
}

fn importPath(arena: Allocator, mod: anytype, dir_abs: []const u8) ![]const u8 {
    const rel = try std.fs.path.relative(arena, ".", null, mod.root, dir_abs);
    if (rel.len == 0 or std.mem.eql(u8, rel, ".")) return mod.path;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ mod.path, rel });
}

pub fn goShadow(ctx: Ctx, u: Unit, out_dir: ?[]const u8, log_abs: []const u8) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const src_abs = try cwd.realPathFileAlloc(ctx.io, u.source, ctx.arena);
    const wdir_abs = try cwd.realPathFileAlloc(ctx.io, std.fs.path.dirname(u.wrapper).?, ctx.arena);
    const mod = (try goModule(ctx, std.fs.path.dirname(src_abs).?)) orelse {
        try ctx.err.print("error: no go.mod above {s}: the shadow package imports the original by its module path\n", .{u.source});
        return error.Reported;
    };
    if (cwd.statFile(ctx.io, try std.fs.path.join(ctx.arena, &.{ wdir_abs, "go.mod" }), .{})) |_| {
        try ctx.err.print("error: {s} has its own go.mod; the shadow package imports zigport from module {s} (remove that go.mod, or add a replace directive)\n", .{ std.fs.path.dirname(u.wrapper).?, mod.path });
        return error.Reported;
    } else |_| {}
    const orig_path = try importPath(ctx.arena, mod, std.fs.path.dirname(src_abs).?);
    const port_path = try importPath(ctx.arena, mod, wdir_abs);
    const dir = out_dir orelse try std.fmt.allocPrint(ctx.arena, "{s}/go/zigshadow", .{u.port_dir});
    const structs = try goStructs(ctx.arena, try cwd.readFileAlloc(ctx.io, u.source, ctx.arena, .limited(64 << 20)));

    var aw: Io.Writer.Allocating = .init(ctx.arena);
    const w = &aw.writer;
    try w.print(
        \\// Code generated by `zig-anything shadow {[n]s}`. DO NOT EDIT.
        \\
        \\// Package zigshadow has the original's functions and types. Import it
        \\// where the code imported the original: every call returns the
        \\// original's results, the Zig port runs too, and a mismatch is logged
        \\// to $ZIG_ANYTHING_SHADOW_LOG (default {[log]s}).
        \\package zigshadow
        \\
        \\import (
        \\    "encoding/json"
        \\    "fmt"
        \\    "os"
        \\    "reflect"
        \\    "sync"
        \\
        \\    zaorig "{[o]s}"
        \\    zaport "{[p]s}"
        \\)
        \\
        \\var zaLogMu sync.Mutex
        \\
        \\func zaRun(f reflect.Value, args []reflect.Value) (out []reflect.Value, panicked any) {{
        \\    defer func() {{
        \\        if r := recover(); r != nil {{
        \\            panicked = r
        \\        }}
        \\    }}()
        \\    return f.Call(args), nil
        \\}}
        \\
        \\var zaErrorType = reflect.TypeOf((*error)(nil)).Elem()
        \\
        \\// Results as text: values through the codec, errors by message (Go
        \\// errors have no type), panics as such.
        \\func zaDescribe(out []reflect.Value, p any) string {{
        \\    if p != nil {{
        \\        return "panic"
        \\    }}
        \\    s := ""
        \\    for i, v := range out {{
        \\        if i > 0 {{
        \\            s += ", "
        \\        }}
        \\        if v.Type() == zaErrorType {{
        \\            if v.IsNil() {{
        \\                s += "nil"
        \\            }} else {{
        \\                s += "error: " + v.Interface().(error).Error()
        \\            }}
        \\            continue
        \\        }}
        \\        s += Enc(v)
        \\    }}
        \\    return s
        \\}}
        \\
        \\func zaShadow(name string, of, pf any, args ...any) []any {{
        \\    ov, pv := reflect.ValueOf(of), reflect.ValueOf(pf)
        \\    oargs := make([]reflect.Value, len(args))
        \\    for i := range args {{
        \\        oargs[i] = reflect.ValueOf(&args[i]).Elem().Elem()
        \\        if !oargs[i].IsValid() {{
        \\            oargs[i] = reflect.Zero(ov.Type().In(i))
        \\        }}
        \\    }}
        \\    oout, opanic := zaRun(ov, oargs)
        \\    // The port's own types (zigport redeclares the structs): through the codec.
        \\    pargs := make([]reflect.Value, len(args))
        \\    ok := true
        \\    texts := make([]json.RawMessage, len(args))
        \\    for i := range args {{
        \\        text := Enc(oargs[i])
        \\        texts[i] = json.RawMessage(text)
        \\        x, err := Parse([]byte(text))
        \\        if err == nil {{
        \\            pargs[i], err = Dec(x, pv.Type().In(i))
        \\        }}
        \\        if err != nil {{
        \\            ok = false
        \\        }}
        \\    }}
        \\    if ok {{
        \\        pout, ppanic := zaRun(pv, pargs)
        \\        want, got := zaDescribe(oout, opanic), zaDescribe(pout, ppanic)
        \\        if want != got {{
        \\            zaLog(name, texts, want, got)
        \\        }}
        \\    }}
        \\    if opanic != nil {{
        \\        panic(opanic)
        \\    }}
        \\    res := make([]any, len(oout))
        \\    for i, v := range oout {{
        \\        res[i] = v.Interface()
        \\    }}
        \\    return res
        \\}}
        \\
        \\func zaLog(name string, args []json.RawMessage, want, got string) {{
        \\    path := os.Getenv("ZIG_ANYTHING_SHADOW_LOG")
        \\    if path == "" {{
        \\        path = {[logq]f}
        \\    }}
        \\    line, _ := json.Marshal(map[string]any{{"unit": "{[n]s}", "fn": name, "args": args, "original": want, "port": got}})
        \\    zaLogMu.Lock()
        \\    defer zaLogMu.Unlock()
        \\    if f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644); err == nil {{
        \\        fmt.Fprintln(f, string(line))
        \\        f.Close()
        \\    }}
        \\}}
        \\
        \\func zaErr(v any) error {{
        \\    if v == nil {{
        \\        return nil
        \\    }}
        \\    return v.(error)
        \\}}
        \\
    , .{ .n = u.name, .log = log_abs, .logq = std.json.fmt(log_abs, .{}), .o = orig_path, .p = port_path });
    // The original's types, as aliases: callers keep using zigshadow.Point.
    for (structs) |s| try w.print("\n// {s} is the original's type.\ntype {s} = zaorig.{s}\n", .{ s, s, s });
    for (u.functions) |f| {
        var results: std.ArrayList([]const u8) = .empty;
        if (f.creturns) |cr| if (cr.len > 0) {
            var it = std.mem.splitScalar(u8, cr, ',');
            while (it.next()) |r| try results.append(ctx.arena, std.mem.trim(u8, r, " "));
        };
        try w.print("\n// {s} returns the original's results and checks the port's against them.\nfunc {s}(", .{ f.name, f.name });
        for (f.params, 0..) |p, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{s} {s}", .{ p.name, try qualify(ctx.arena, p.ctype orelse "int", structs, "zaorig") });
        }
        try w.writeAll(")");
        if (results.items.len == 1) {
            try w.print(" {s}", .{try qualify(ctx.arena, results.items[0], structs, "zaorig")});
        } else if (results.items.len > 1) {
            try w.writeAll(" (");
            for (results.items, 0..) |r, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(try qualify(ctx.arena, r, structs, "zaorig"));
            }
            try w.writeAll(")");
        }
        try w.print(" {{\n\t{s}zaShadow(\"{s}\", zaorig.{s}, zaport.{s}", .{ if (results.items.len > 0) "r := " else "", f.name, f.name, f.name });
        for (f.params) |p| try w.print(", {s}", .{p.name});
        try w.writeAll(")\n");
        if (results.items.len > 0) {
            try w.writeAll("\treturn ");
            for (results.items, 0..) |r, i| {
                if (i > 0) try w.writeAll(", ");
                if (std.mem.eql(u8, r, "error")) try w.print("zaErr(r[{d}])", .{i}) else try w.print("r[{d}].({s})", .{ i, try qualify(ctx.arena, r, structs, "zaorig") });
            }
            try w.writeAll("\n");
        }
        try w.writeAll("}\n");
    }
    try write(ctx, try std.fs.path.join(ctx.arena, &.{ dir, "zigshadow.go" }), aw.written());
    try write(ctx, try std.fs.path.join(ctx.arena, &.{ dir, "codec.go" }), try std.mem.replaceOwned(u8, ctx.arena, lang_mod.go_driver, "__PKG__", "zigshadow"));
    return dir;
}

// ------------------------------------------------------------ Java / Kotlin

fn boxed(t: []const u8) []const u8 {
    const table = [_][2][]const u8{ .{ "int", "Integer" }, .{ "long", "Long" }, .{ "short", "Short" }, .{ "byte", "Byte" }, .{ "double", "Double" }, .{ "float", "Float" }, .{ "boolean", "Boolean" }, .{ "char", "Character" } };
    for (table) |e| if (std.mem.eql(u8, t, e[0])) return e[1];
    return t;
}

pub fn javaShadow(ctx: Ctx, u: Unit, out_path: ?[]const u8, log_abs: []const u8) ![]const u8 {
    const module = u.module orelse u.name;
    const dot = std.mem.lastIndexOfScalar(u8, module, '.');
    const pkg = if (dot) |d| module[0..d] else "";
    const simple = if (dot) |d| module[d + 1 ..] else module;
    const cls = try std.fmt.allocPrint(ctx.arena, "{s}Shadow", .{simple});
    const path = out_path orelse try std.fmt.allocPrint(ctx.arena, "{s}/java/shadow/{s}.java", .{ u.port_dir, cls });
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    const w = &aw.writer;
    try w.print("// Generated by `zig-anything shadow {s}`. Do not edit.\n", .{u.name});
    if (pkg.len > 0) try w.print("package {s};\n", .{pkg});
    try w.print(
        \\
        \\/**
        \\ * {[m]s}'s methods: call these where the code called {[s]s}. Every call
        \\ * returns the original's result (or throws its exception), the Zig port
        \\ * runs too, and a mismatch is logged to $ZIG_ANYTHING_SHADOW_LOG
        \\ * (default {[log]s}).
        \\ */
        \\public final class {[c]s} {{
        \\    private {[c]s}() {{}}
        \\
        \\    private interface Call {{
        \\        Object run() throws Throwable;
        \\    }}
        \\
        \\    private static final String LOG = System.getenv("ZIG_ANYTHING_SHADOW_LOG") != null
        \\        ? System.getenv("ZIG_ANYTHING_SHADOW_LOG") : {[logq]f};
        \\
        \\    // A result as text (the codec), an exception by its type name.
        \\    private static String describe(Call c, Object[] slot) {{
        \\        try {{
        \\            Object v = c.run();
        \\            slot[0] = v;
        \\            return "ok " + zigport.ZaJson.enc(v);
        \\        }} catch (Throwable t) {{
        \\            slot[0] = t;
        \\            String type = t instanceof zigport.ZaJson.ZigPortException ? ((zigport.ZaJson.ZigPortException) t).type : t.getClass().getSimpleName();
        \\            return "err " + type;
        \\        }}
        \\    }}
        \\
        \\    private static synchronized void log(String fn, Object[] args, String want, String got) {{
        \\        try (java.io.FileWriter f = new java.io.FileWriter(LOG, true)) {{
        \\            f.write("{{\"unit\":\"{[n]s}\",\"fn\":" + zigport.ZaJson.enc(fn) + ",\"args\":" + zigport.ZaJson.enc(java.util.Arrays.asList(args))
        \\                + ",\"original\":" + zigport.ZaJson.enc(want) + ",\"port\":" + zigport.ZaJson.enc(got) + "}}\n");
        \\        }} catch (java.io.IOException ignored) {{
        \\            // the log is best effort
        \\        }}
        \\    }}
        \\
        \\    @SuppressWarnings("unchecked")
        \\    private static <T extends Throwable> RuntimeException sneaky(Throwable t) throws T {{
        \\        throw (T) t;
        \\    }}
        \\
        \\    private static Object shadow(String fn, Object[] args, Call original, Call port) {{
        \\        Object[] o = new Object[1];
        \\        Object[] p = new Object[1];
        \\        String want = describe(original, o);
        \\        String got = describe(port, p);
        \\        if (!want.equals(got)) log(fn, args, want, got);
        \\        if (want.startsWith("err ")) throw {[c]s}.<RuntimeException>sneaky((Throwable) o[0]);
        \\        return o[0];
        \\    }}
        \\
    , .{ .m = module, .s = simple, .c = cls, .n = u.name, .log = log_abs, .logq = std.json.fmt(log_abs, .{}) });
    for (u.functions) |f| {
        const rt = f.creturns orelse "void";
        const is_void = std.mem.eql(u8, rt, "void");
        try w.print("\n    @SuppressWarnings(\"unchecked\")\n    public static {s} {s}(", .{ rt, f.name });
        for (f.params, 0..) |p, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("final {s} {s}", .{ p.ctype orelse "int", p.name });
        }
        try w.writeAll(") {\n        ");
        if (!is_void) try w.print("return ({s}) ", .{boxed(rt)});
        try w.print("shadow(\"{s}\", new Object[] {{", .{f.name});
        var args: std.ArrayList(u8) = .empty;
        for (f.params, 0..) |p, i| {
            if (i > 0) try args.appendSlice(ctx.arena, ", ");
            try args.appendSlice(ctx.arena, p.name);
        }
        try w.writeAll(args.items);
        if (is_void) {
            try w.print("}}, () -> {{ {s}.{s}({s}); return null; }}, () -> {{ zigport.ZigPort.{s}({s}); return null; }});\n    }}\n", .{ module, f.name, args.items, f.name, args.items });
        } else {
            try w.print("}}, () -> {s}.{s}({s}), () -> zigport.ZigPort.{s}({s}));\n    }}\n", .{ module, f.name, args.items, f.name, args.items });
        }
    }
    try w.writeAll("}\n");
    try write(ctx, path, aw.written());
    return path;
}

// ------------------------------------------------------------ C

const CKind = enum { void, string, float, signed, unsigned, other };

fn cKind(t0: []const u8) CKind {
    const t = std.mem.trim(u8, t0, " ");
    if (std.mem.eql(u8, t, "void")) return .void;
    if (std.mem.indexOfScalar(u8, t, '*') != null) return if (std.mem.indexOf(u8, t, "char") != null) .string else .other;
    if (std.mem.indexOf(u8, t, "double") != null or std.mem.indexOf(u8, t, "float") != null) return .float;
    if (std.mem.indexOf(u8, t, "unsigned") != null or std.mem.startsWith(u8, t, "uint") or std.mem.eql(u8, t, "size_t") or std.mem.indexOf(u8, t, "bool") != null) return .unsigned;
    return .signed;
}

pub fn cShadow(ctx: Ctx, u: Unit, out_path: ?[]const u8, log_abs: []const u8) ![]const u8 {
    const path = out_path orelse try std.fmt.allocPrint(ctx.arena, "{s}/c/{s}_shadow.c", .{ u.port_dir, u.name });
    const flags_path = try std.fmt.allocPrint(ctx.arena, "{s}.flags", .{path[0 .. path.len - 2]});
    const lib = try scaffold.libPath(ctx.arena, u, .native);
    const lib_abs = Io.Dir.cwd().realPathFileAlloc(ctx.io, lib, ctx.arena) catch try std.fs.path.resolve(ctx.arena, &.{ try Io.Dir.cwd().realPathFileAlloc(ctx.io, ".", ctx.arena), lib });
    const env_name = try std.ascii.allocUpperString(ctx.arena, u.name);
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    const w = &aw.writer;
    try w.print(
        \\/* Generated by `zig-anything shadow {[n]s}`. Do not edit.
        \\ *
        \\ * The original's functions, run twice: compile the original with the
        \\ * flags in {[flags]s} (its functions become za_orig_*), compile this
        \\ * file, and link both instead of the original. Every call returns the
        \\ * original's result; the Zig port (loaded with dlopen, so its symbols do
        \\ * not clash with these) runs too, and a mismatch is logged to
        \\ * $ZIG_ANYTHING_SHADOW_LOG (default {[log]s}). A crash in the port ends
        \\ * the program: check crashes with `zig-anything diff` first. */
        \\#include <dlfcn.h>
        \\#include <math.h>
        \\#include <stdbool.h>
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\#include <stdio.h>
        \\#include <stdlib.h>
        \\#include <string.h>
        \\
        \\static void *za_port(void) {{
        \\    static void *h;
        \\    if (!h) {{
        \\        const char *p = getenv("ZIG_ANYTHING_LIB_{[e]s}");
        \\        h = dlopen(p && *p ? p : {[lib]f}, RTLD_NOW | RTLD_LOCAL);
        \\    }}
        \\    return h;
        \\}}
        \\
        \\static void za_str(FILE *f, const char *s) {{
        \\    if (!s) {{ fputs("null", f); return; }}
        \\    fputc('"', f);
        \\    for (; *s; s++) {{
        \\        if (*s == '"' || *s == '\\') fprintf(f, "\\%c", *s);
        \\        else if ((unsigned char)*s < 0x20) fprintf(f, "\\u%04x", (unsigned char)*s);
        \\        else fputc(*s, f);
        \\    }}
        \\    fputc('"', f);
        \\}}
        \\
        \\static FILE *za_log_open(void) {{
        \\    const char *p = getenv("ZIG_ANYTHING_SHADOW_LOG");
        \\    return fopen(p && *p ? p : {[logq]f}, "a");
        \\}}
        \\
        \\static bool za_same_f(double a, double b) {{
        \\    if (isnan(a) || isnan(b)) return isnan(a) && isnan(b);
        \\    return a == b && signbit(a) == signbit(b);
        \\}}
        \\
        \\static bool za_same_s(const char *a, const char *b) {{
        \\    if (!a || !b) return a == b;
        \\    return strcmp(a, b) == 0;
        \\}}
        \\
    , .{ .n = u.name, .flags = std.fs.path.basename(flags_path), .log = log_abs, .logq = std.json.fmt(log_abs, .{}), .e = env_name, .lib = std.json.fmt(lib_abs, .{}) });
    var flags: std.ArrayList(u8) = .empty;
    for (u.functions) |f| {
        const rt = f.creturns orelse "int";
        const k = cKind(rt);
        try flags.print(ctx.arena, "-D{s}=za_orig_{s} ", .{ f.name, f.name });
        var params: std.ArrayList(u8) = .empty;
        var args: std.ArrayList(u8) = .empty;
        for (f.params, 0..) |p, i| {
            if (i > 0) {
                try params.appendSlice(ctx.arena, ", ");
                try args.appendSlice(ctx.arena, ", ");
            }
            try params.print(ctx.arena, "{s} {s}", .{ p.ctype orelse "int", p.name });
            try args.appendSlice(ctx.arena, p.name);
        }
        const plist = if (params.items.len == 0) "void" else params.items;
        try w.print("\n{s} za_orig_{s}({s});\n\n{s} {s}({s}) {{\n", .{ rt, f.name, plist, rt, f.name, plist });
        try w.print("    {s} (*za_p)({s}) = ({s} (*)({s}))dlsym(za_port(), \"{s}\");\n", .{ rt, plist, rt, plist, f.name });
        if (k == .void) {
            try w.print("    za_orig_{s}({s});\n    if (za_p) za_p({s});\n}}\n", .{ f.name, args.items, args.items });
            continue;
        }
        try w.print("    {s} za_o = za_orig_{s}({s});\n    if (za_p) {{\n        {s} za_q = za_p({s});\n", .{ rt, f.name, args.items, rt, args.items });
        const same = switch (k) {
            .float => "za_same_f((double)za_o, (double)za_q)",
            .string => "za_same_s((const char *)za_o, (const char *)za_q)",
            .other => "za_o == za_q",
            else => "za_o == za_q",
        };
        try w.print("        if (!({s})) {{\n            FILE *za_f = za_log_open();\n            if (za_f) {{\n                fputs(\"{{\\\"unit\\\":\\\"{s}\\\",\\\"fn\\\":\\\"{s}\\\",\\\"original\\\":\", za_f);\n", .{ same, u.name, f.name });
        const printer = switch (k) {
            .float => "fprintf(za_f, \"%.17g\", (double)%s)",
            .string => "za_str(za_f, (const char *)%s)",
            .unsigned => "fprintf(za_f, \"%llu\", (unsigned long long)%s)",
            .other => "fprintf(za_f, \"\\\"%p\\\"\", (void *)%s)",
            else => "fprintf(za_f, \"%lld\", (long long)%s)",
        };
        try w.print("                {s};\n                fputs(\",\\\"port\\\":\", za_f);\n                {s};\n                fputs(\"}}\\n\", za_f);\n                fclose(za_f);\n            }}\n        }}\n    }}\n    return za_o;\n}}\n", .{
            try std.mem.replaceOwned(u8, ctx.arena, printer, "%s", "za_o"),
            try std.mem.replaceOwned(u8, ctx.arena, printer, "%s", "za_q"),
        });
    }
    try flags.append(ctx.arena, '\n');
    try write(ctx, path, aw.written());
    try write(ctx, flags_path, flags.items);
    return path;
}
