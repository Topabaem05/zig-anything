//! Finds exported function definitions in a C source file and maps their
//! scalar and string types for recording.
//!
//! Supported: integer types (int, unsigned, short, long, long long, char
//! variants, <stdint.h> types, size_t, ssize_t), bool/_Bool, float, double,
//! `const char *` / `char *` (NUL-terminated text), void returns.
//! Anything else (structs, other pointers, arrays, varargs) is reported as a
//! risk and the function is skipped. `static` functions are skipped.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const CType = struct {
    /// Dialect type for the generator.
    dialect: []const u8,
    /// ctypes name used by the driver.
    ctypes: []const u8,
    /// Zig type of the export.
    zig: []const u8,
};

pub fn mapType(raw: []const u8) ?CType {
    var buf: [128]u8 = undefined;
    const t = normalize(&buf, raw) orelse return null;
    const table = [_]struct { []const u8, CType }{
        .{ "void", .{ .dialect = "None", .ctypes = "None", .zig = "void" } },
        .{ "int", .{ .dialect = "i32", .ctypes = "c_int", .zig = "c_int" } },
        .{ "signed", .{ .dialect = "i32", .ctypes = "c_int", .zig = "c_int" } },
        .{ "signed int", .{ .dialect = "i32", .ctypes = "c_int", .zig = "c_int" } },
        .{ "unsigned", .{ .dialect = "u32", .ctypes = "c_uint", .zig = "c_uint" } },
        .{ "unsigned int", .{ .dialect = "u32", .ctypes = "c_uint", .zig = "c_uint" } },
        .{ "short", .{ .dialect = "i16", .ctypes = "c_short", .zig = "c_short" } },
        .{ "short int", .{ .dialect = "i16", .ctypes = "c_short", .zig = "c_short" } },
        .{ "unsigned short", .{ .dialect = "u16", .ctypes = "c_ushort", .zig = "c_ushort" } },
        .{ "long", .{ .dialect = "i64", .ctypes = "c_long", .zig = "c_long" } },
        .{ "long int", .{ .dialect = "i64", .ctypes = "c_long", .zig = "c_long" } },
        .{ "unsigned long", .{ .dialect = "u64", .ctypes = "c_ulong", .zig = "c_ulong" } },
        .{ "long long", .{ .dialect = "i64", .ctypes = "c_longlong", .zig = "c_longlong" } },
        .{ "unsigned long long", .{ .dialect = "u64", .ctypes = "c_ulonglong", .zig = "c_ulonglong" } },
        .{ "char", .{ .dialect = "i8", .ctypes = "c_byte", .zig = "i8" } },
        .{ "signed char", .{ .dialect = "i8", .ctypes = "c_byte", .zig = "i8" } },
        .{ "unsigned char", .{ .dialect = "u8", .ctypes = "c_ubyte", .zig = "u8" } },
        .{ "int8_t", .{ .dialect = "i8", .ctypes = "c_int8", .zig = "i8" } },
        .{ "int16_t", .{ .dialect = "i16", .ctypes = "c_int16", .zig = "i16" } },
        .{ "int32_t", .{ .dialect = "i32", .ctypes = "c_int32", .zig = "i32" } },
        .{ "int64_t", .{ .dialect = "i64", .ctypes = "c_int64", .zig = "i64" } },
        .{ "uint8_t", .{ .dialect = "u8", .ctypes = "c_uint8", .zig = "u8" } },
        .{ "uint16_t", .{ .dialect = "u16", .ctypes = "c_uint16", .zig = "u16" } },
        .{ "uint32_t", .{ .dialect = "u32", .ctypes = "c_uint32", .zig = "u32" } },
        .{ "uint64_t", .{ .dialect = "u64", .ctypes = "c_uint64", .zig = "u64" } },
        .{ "size_t", .{ .dialect = "u64", .ctypes = "c_size_t", .zig = "usize" } },
        .{ "ssize_t", .{ .dialect = "i64", .ctypes = "c_ssize_t", .zig = "isize" } },
        .{ "ptrdiff_t", .{ .dialect = "i64", .ctypes = "c_ssize_t", .zig = "isize" } },
        .{ "bool", .{ .dialect = "bool", .ctypes = "c_bool", .zig = "bool" } },
        .{ "_Bool", .{ .dialect = "bool", .ctypes = "c_bool", .zig = "bool" } },
        .{ "float", .{ .dialect = "f32", .ctypes = "c_float", .zig = "f32" } },
        .{ "double", .{ .dialect = "float", .ctypes = "c_double", .zig = "f64" } },
        .{ "const char *", .{ .dialect = "str", .ctypes = "c_char_p", .zig = "[*:0]const u8" } },
        .{ "char const *", .{ .dialect = "str", .ctypes = "c_char_p", .zig = "[*:0]const u8" } },
        .{ "char *", .{ .dialect = "str", .ctypes = "c_char_p", .zig = "[*:0]const u8" } },
    };
    for (table) |e| if (std.mem.eql(u8, t, e[0])) return e[1];
    return null;
}

/// Collapses spaces, drops `extern`, writes pointers as ` *`.
fn normalize(buf: []u8, raw: []const u8) ?[]const u8 {
    var n: usize = 0;
    var prev_space = true;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c == '*') {
            if (n > 0 and buf[n - 1] != ' ') {
                if (n >= buf.len) return null;
                buf[n] = ' ';
                n += 1;
            }
            if (n >= buf.len) return null;
            buf[n] = '*';
            n += 1;
            prev_space = false;
            continue;
        }
        if (std.ascii.isWhitespace(c)) {
            if (!prev_space and n > 0) {
                if (n >= buf.len) return null;
                buf[n] = ' ';
                n += 1;
            }
            prev_space = true;
            continue;
        }
        if (n > 0 and buf[n - 1] == '*') {
            if (n >= buf.len) return null;
            buf[n] = ' ';
            n += 1;
        }
        if (n >= buf.len) return null;
        buf[n] = c;
        n += 1;
        prev_space = false;
    }
    var out = std.mem.trim(u8, buf[0..n], " ");
    if (std.mem.startsWith(u8, out, "extern ")) out = out["extern ".len..];
    return out;
}

/// Replaces comments, string and char literals and preprocessor lines with
/// spaces, keeping newlines (so line numbers stay right).
pub fn strip(arena: Allocator, src: []const u8) ![]u8 {
    const out = try arena.dupe(u8, src);
    var i: usize = 0;
    var line_start = true;
    while (i < out.len) {
        const c = out[i];
        if (line_start and c == '#') {
            // Preprocessor line, with backslash continuations.
            while (i < out.len and out[i] != '\n') : (i += 1) {
                if (out[i] == '\\' and i + 1 < out.len and out[i + 1] == '\n') {
                    out[i] = ' ';
                    i += 1;
                    continue;
                }
                out[i] = ' ';
            }
            continue;
        }
        if (c == '/' and i + 1 < out.len and out[i + 1] == '*') {
            while (i < out.len and !(out[i] == '*' and i + 1 < out.len and out[i + 1] == '/')) : (i += 1) {
                if (out[i] != '\n') out[i] = ' ';
            }
            if (i + 1 < out.len) {
                out[i] = ' ';
                out[i + 1] = ' ';
                i += 2;
            }
            continue;
        }
        if (c == '/' and i + 1 < out.len and out[i + 1] == '/') {
            while (i < out.len and out[i] != '\n') : (i += 1) out[i] = ' ';
            continue;
        }
        if (c == '"' or c == '\'') {
            const q = c;
            out[i] = ' ';
            i += 1;
            while (i < out.len and out[i] != q and out[i] != '\n') : (i += 1) {
                if (out[i] == '\\' and i + 1 < out.len) {
                    out[i] = ' ';
                    i += 1;
                }
                out[i] = ' ';
            }
            if (i < out.len and out[i] == q) out[i] = ' ';
            i += 1;
            continue;
        }
        if (c == '\n') line_start = true else if (!std.ascii.isWhitespace(c)) line_start = false;
        i += 1;
    }
    return out;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

const Param = struct { name: []const u8, type: []const u8, ctype: []const u8 };
const Func = struct { name: []const u8, params: []const Param, returns: []const u8, creturns: []const u8, line: u32 };
const Risk = struct { line: u32, kind: []const u8, detail: []const u8 };

pub fn analyzeText(arena: Allocator, source_path: []const u8, src: []const u8) ![]const u8 {
    const s = try strip(arena, src);
    var funcs: std.ArrayList(Func) = .empty;
    var risks: std.ArrayList(Risk) = .empty;
    var depth: usize = 0;
    var decl_start: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '{' => {
                if (depth == 0) try candidate(arena, s, decl_start, i, &funcs, &risks);
                depth += 1;
            },
            '}' => {
                if (depth > 0) depth -= 1;
                if (depth == 0) decl_start = i + 1;
            },
            ';' => if (depth == 0) {
                decl_start = i + 1;
            },
            else => {},
        }
    }
    var aw: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{
        .schema = "zig-anything/analyze@1",
        .lang = "c",
        .source = source_path,
        .functions = funcs.items,
        .risks = risks.items,
    }, .{}, &aw.writer);
    return aw.toOwnedSlice();
}

fn lineOf(s: []const u8, pos: usize) u32 {
    return @intCast(std.mem.count(u8, s[0..pos], "\n") + 1);
}

fn candidate(arena: Allocator, s: []const u8, start: usize, brace: usize, funcs: *std.ArrayList(Func), risks: *std.ArrayList(Risk)) !void {
    const text = std.mem.trim(u8, s[start..brace], " \t\r\n");
    if (text.len == 0 or text[text.len - 1] != ')') return;
    // Matching '(' of the last ')'.
    var d: usize = 0;
    var open: ?usize = null;
    var k: usize = text.len;
    while (k > 0) {
        k -= 1;
        if (text[k] == ')') d += 1 else if (text[k] == '(') {
            d -= 1;
            if (d == 0) {
                open = k;
                break;
            }
        }
    }
    const op = open orelse return;
    var ne = op;
    while (ne > 0 and text[ne - 1] == ' ') ne -= 1;
    var ns = ne;
    while (ns > 0 and isIdent(text[ns - 1])) ns -= 1;
    const name = text[ns..ne];
    if (name.len == 0) return;
    const head = std.mem.trim(u8, text[0..ns], " \t\r\n");
    if (head.len == 0) return; // K&R or macro call
    const line = lineOf(s, start + (text.ptr - s[start..].ptr) + ns);
    // Keywords that look like calls.
    for ([_][]const u8{ "if", "while", "for", "switch", "return", "sizeof" }) |kw| if (std.mem.eql(u8, name, kw)) return;

    var words = std.mem.tokenizeAny(u8, head, " \t\r\n");
    var ret_parts: std.ArrayList(u8) = .empty;
    var is_static = false;
    while (words.next()) |w| {
        if (std.mem.eql(u8, w, "static")) is_static = true;
        if (std.mem.eql(u8, w, "static") or std.mem.eql(u8, w, "inline") or std.mem.eql(u8, w, "extern") or std.mem.eql(u8, w, "__inline")) continue;
        if (ret_parts.items.len > 0) try ret_parts.append(arena, ' ');
        try ret_parts.appendSlice(arena, w);
    }
    if (is_static) {
        try risks.append(arena, .{ .line = line, .kind = "static", .detail = try std.fmt.allocPrint(arena, "{s} is static (not exported); skipped", .{name}) });
        return;
    }
    const ret = mapType(ret_parts.items) orelse {
        try risks.append(arena, .{ .line = line, .kind = "type", .detail = try std.fmt.allocPrint(arena, "{s}: unsupported return type '{s}'; skipped", .{ name, ret_parts.items }) });
        return;
    };

    const plist = std.mem.trim(u8, text[op + 1 .. text.len - 1], " \t\r\n");
    var params: std.ArrayList(Param) = .empty;
    if (plist.len > 0 and !std.mem.eql(u8, plist, "void")) {
        var it = std.mem.splitScalar(u8, plist, ',');
        var idx: usize = 0;
        while (it.next()) |raw| : (idx += 1) {
            const p = std.mem.trim(u8, raw, " \t\r\n");
            if (std.mem.eql(u8, p, "...") or std.mem.indexOfAny(u8, p, "[(") != null) {
                try risks.append(arena, .{ .line = line, .kind = "type", .detail = try std.fmt.allocPrint(arena, "{s}: unsupported parameter '{s}'; skipped", .{ name, p }) });
                return;
            }
            var pe = p.len;
            var ps = pe;
            while (ps > 0 and isIdent(p[ps - 1])) ps -= 1;
            var pname = p[ps..pe];
            var ptype = std.mem.trim(u8, p[0..ps], " \t");
            if (ptype.len == 0 or mapType(ptype) == null and mapType(p) != null) {
                // Unnamed parameter: the whole text is the type.
                ptype = p;
                pname = try std.fmt.allocPrint(arena, "arg{d}", .{idx});
                pe = ps;
            }
            const ct = mapType(ptype) orelse {
                try risks.append(arena, .{ .line = line, .kind = "type", .detail = try std.fmt.allocPrint(arena, "{s}: unsupported parameter type '{s}'; skipped", .{ name, ptype }) });
                return;
            };
            var nb: [128]u8 = undefined;
            try params.append(arena, .{ .name = pname, .type = ct.dialect, .ctype = try arena.dupe(u8, normalize(&nb, ptype).?) });
        }
    }
    var rb: [128]u8 = undefined;
    try funcs.append(arena, .{
        .name = name,
        .params = params.items,
        .returns = ret.dialect,
        .creturns = try arena.dupe(u8, normalize(&rb, ret_parts.items).?),
        .line = line,
    });
}

pub fn analyze(arena: Allocator, io: Io, source: []const u8) ![]const u8 {
    const src = try Io.Dir.cwd().readFileAlloc(io, source, arena, .limited(64 << 20));
    return analyzeText(arena, source, src);
}

test "finds exported C functions and maps types" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try analyzeText(a, "x.c",
        \\#include <stdint.h>
        \\/* int fake(int x) { */
        \\static int helper(int x) { return x; }
        \\int add(int a, int b) { if (a) { return a + b; } return b; }
        \\uint32_t
        \\hash(const char *s) { return 1; }
        \\double scale(double x, float f) { return x * f; }
        \\void nothing(void) {}
        \\struct pt mk(int x) { struct pt p; return p; }
        \\int sum(int *xs, size_t n) { return 0; }
        \\const char *greet(void) { return "{"; }
    );
    const R = struct {
        functions: []const struct { name: []const u8, returns: []const u8, creturns: []const u8, line: u32, params: []const struct { name: []const u8, type: []const u8, ctype: []const u8 } },
        risks: []const struct { kind: []const u8 },
    };
    const r = try std.json.parseFromSliceLeaky(R, a, json, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(usize, 5), r.functions.len);
    try std.testing.expectEqualStrings("add", r.functions[0].name);
    try std.testing.expectEqual(@as(u32, 4), r.functions[0].line);
    try std.testing.expectEqualStrings("hash", r.functions[1].name);
    try std.testing.expectEqualStrings("u32", r.functions[1].returns);
    try std.testing.expectEqualStrings("const char *", r.functions[1].params[0].ctype);
    try std.testing.expectEqualStrings("f32", r.functions[2].params[1].type);
    try std.testing.expectEqualStrings("None", r.functions[3].returns);
    try std.testing.expectEqualStrings("greet", r.functions[4].name);
    try std.testing.expectEqualStrings("str", r.functions[4].returns);
    try std.testing.expectEqual(@as(usize, 3), r.risks.len); // static, struct return, int* param
}
