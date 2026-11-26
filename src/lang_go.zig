//! Go units: exported package-level functions of one .go file.
//!
//! Driver (zig-anything/units/<unit>/go/, a Go module "zadriver"):
//!   orig/          copy of the original file (its package)
//!   port/          the typed wrapper, linked against the Zig port
//!   za/            codec and the JSONL loop
//!   cmd/original/  binary that calls the original through reflection
//!   cmd/port/      binary that calls the wrapper the same way
//!   cmd/bench/     binary that times both (built once the port is built)
//!   run.sh         `run.sh <mode> <unit.json>` picks the binary
//! The caller-facing wrapper is zig/<unit>/go/zigport/ (package zigport).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const lang_mod = @import("lang.zig");
const scaffold = @import("scaffold.zig");
const unit_mod = @import("unit.zig");
const Unit = unit_mod.Unit;
const unitcmd = @import("unitcmd.zig");
const Ctx = unitcmd.Ctx;
const exec = @import("exec.zig");

// ------------------------------------------------------------ analysis

/// Replaces comments and string literals with spaces (keeps newlines).
pub fn strip(arena: Allocator, src: []const u8) ![]u8 {
    const out = try arena.dupe(u8, src);
    var i: usize = 0;
    while (i < out.len) {
        const c = out[i];
        if (c == '/' and i + 1 < out.len and out[i + 1] == '/') {
            while (i < out.len and out[i] != '\n') : (i += 1) out[i] = ' ';
        } else if (c == '/' and i + 1 < out.len and out[i + 1] == '*') {
            while (i < out.len and !(out[i] == '*' and i + 1 < out.len and out[i + 1] == '/')) : (i += 1) {
                if (out[i] != '\n') out[i] = ' ';
            }
            if (i + 1 < out.len) {
                out[i] = ' ';
                out[i + 1] = ' ';
            }
            i += 2;
        } else if (c == '`') {
            out[i] = ' ';
            i += 1;
            while (i < out.len and out[i] != '`') : (i += 1) {
                if (out[i] != '\n') out[i] = ' ';
            }
            if (i < out.len) out[i] = ' ';
            i += 1;
        } else if (c == '"' or c == '\'') {
            out[i] = ' ';
            i += 1;
            while (i < out.len and out[i] != c and out[i] != '\n') : (i += 1) {
                if (out[i] == '\\' and i + 1 < out.len) {
                    out[i] = ' ';
                    i += 1;
                }
                out[i] = ' ';
            }
            if (i < out.len and out[i] == c) out[i] = ' ';
            i += 1;
        } else i += 1;
    }
    return out;
}

/// Struct types of the file: name -> record dialect (`{X: float, Y: int}`).
pub const Structs = std.StringHashMapUnmanaged([]const u8);

/// Top-level `type Name struct { ... }` declarations whose fields are all
/// exported and of supported types, as record dialect types.
fn collectStructs(arena: Allocator, s: []const u8) !Structs {
    var out: Structs = .empty;
    // Two passes, so a struct may use a struct declared after it.
    for (0..2) |_| {
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, s, i, "\ntype ")) |p| {
            i = p + 1;
            var k = p + "\ntype ".len;
            const ns = k;
            while (k < s.len and (std.ascii.isAlphanumeric(s[k]) or s[k] == '_')) k += 1;
            const name = s[ns..k];
            const rest = std.mem.trimStart(u8, s[k..], " \t");
            if (name.len == 0 or !std.mem.startsWith(u8, rest, "struct")) continue;
            const open = std.mem.indexOfScalarPos(u8, s, k, '{') orelse continue;
            const close = std.mem.indexOfScalarPos(u8, s, open, '}') orelse continue;
            var fields: std.ArrayList(u8) = .empty;
            var ok = true;
            var lines = std.mem.splitScalar(u8, s[open + 1 .. close], '\n');
            while (lines.next()) |raw| {
                var l = std.mem.trim(u8, raw, " \t\r;");
                if (std.mem.indexOfScalar(u8, l, '`')) |bt| l = std.mem.trim(u8, l[0..bt], " \t");
                if (l.len == 0) continue;
                const sp = std.mem.lastIndexOfAny(u8, l, " \t") orelse {
                    ok = false; // embedded field
                    break;
                };
                const ftype = std.mem.trim(u8, l[sp + 1 ..], " \t");
                const d = try dialectWith(arena, ftype, &out) orelse {
                    ok = false;
                    break;
                };
                var names = std.mem.tokenizeAny(u8, l[0..sp], ", \t");
                while (names.next()) |fname| {
                    if (!std.ascii.isUpper(fname[0])) {
                        ok = false; // unexported: the codec cannot carry it
                        break;
                    }
                    if (fields.items.len > 0) try fields.appendSlice(arena, ", ");
                    try fields.print(arena, "{s}: {s}", .{ fname, d });
                }
                if (!ok) break;
            }
            if (ok) try out.put(arena, name, try std.fmt.allocPrint(arena, "{{{s}}}", .{fields.items}));
        }
    }
    return out;
}

/// The text of the struct declarations a wrapper package must repeat.
pub fn structDecls(arena: Allocator, src: []const u8) ![]const u8 {
    const s = try strip(arena, src);
    const structs = try collectStructs(arena, s);
    var aw: Io.Writer.Allocating = .init(arena);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, "\ntype ")) |p| {
        i = p + 1;
        var k = p + "\ntype ".len;
        const ns = k;
        while (k < s.len and (std.ascii.isAlphanumeric(s[k]) or s[k] == '_')) k += 1;
        if (!structs.contains(s[ns..k])) continue;
        const open = std.mem.indexOfScalarPos(u8, s, k, '{') orelse continue;
        const close = std.mem.indexOfScalarPos(u8, s, open, '}') orelse continue;
        // From the original text (strip blanked comments and strings).
        try aw.writer.print("\n// {s} repeats the original's type.\n{s}\n", .{ s[ns..k], src[p + 1 .. close + 1] });
    }
    return aw.toOwnedSlice();
}

/// Go type -> generator dialect, or null when unsupported.
pub fn dialect(arena: Allocator, t_raw: []const u8) !?[]const u8 {
    return dialectWith(arena, t_raw, null);
}

fn dialectWith(arena: Allocator, t_raw: []const u8, structs: ?*const Structs) !?[]const u8 {
    const t = std.mem.trim(u8, t_raw, " \t\r\n");
    const simple = [_][2][]const u8{
        .{ "int", "i64" },   .{ "int64", "i64" },  .{ "int32", "i32" },     .{ "int16", "i16" },   .{ "int8", "i8" },
        .{ "uint", "u64" },  .{ "uint64", "u64" }, .{ "uint32", "u32" },    .{ "uint16", "u16" },  .{ "uint8", "u8" },
        .{ "byte", "u8" },   .{ "rune", "i32" },   .{ "float64", "float" }, .{ "float32", "f32" }, .{ "string", "str" },
        .{ "bool", "bool" },
    };
    for (simple) |s| if (std.mem.eql(u8, t, s[0])) return s[1];
    if (std.mem.eql(u8, t, "[]byte")) return "bytes";
    if (std.mem.startsWith(u8, t, "[]")) {
        const inner = try dialectWith(arena, t[2..], structs) orelse return null;
        return try std.fmt.allocPrint(arena, "list[{s}]", .{inner});
    }
    if (std.mem.startsWith(u8, t, "map[string]")) {
        const inner = try dialectWith(arena, t["map[string]".len..], structs) orelse return null;
        return try std.fmt.allocPrint(arena, "dict[str, {s}]", .{inner});
    }
    if (structs) |m| if (m.get(t)) |rec| return rec;
    return null;
}

fn splitTop(arena: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    for (s, 0..) |c, i| switch (c) {
        '(', '[', '{' => depth += 1,
        ')', ']', '}' => depth -|= 1,
        ',' => if (depth == 0) {
            try out.append(arena, std.mem.trim(u8, s[start..i], " \t\r\n"));
            start = i + 1;
        },
        else => {},
    };
    const last = std.mem.trim(u8, s[start..], " \t\r\n");
    if (last.len > 0) try out.append(arena, last);
    return out.items;
}

const NT = struct { name: []const u8, type: []const u8 };

/// Go parameter lists: `a, b int, s string` or `int, string`.
fn parseList(arena: Allocator, s: []const u8, prefix: []const u8) ![]NT {
    const pieces = try splitTop(arena, s);
    var named = false;
    for (pieces) |p| {
        if (std.mem.indexOfAny(u8, p, " \t") != null and !std.mem.startsWith(u8, p, "map[") and !std.mem.startsWith(u8, p, "[]")) named = true;
    }
    var out: std.ArrayList(NT) = .empty;
    var pending: std.ArrayList([]const u8) = .empty;
    for (pieces, 0..) |p, i| {
        if (!named) {
            try out.append(arena, .{ .name = try std.fmt.allocPrint(arena, "{s}{d}", .{ prefix, i }), .type = p });
            continue;
        }
        if (std.mem.indexOfAny(u8, p, " \t")) |sp| {
            const t = std.mem.trim(u8, p[sp..], " \t");
            for (pending.items) |n| try out.append(arena, .{ .name = n, .type = t });
            pending.clearRetainingCapacity();
            try out.append(arena, .{ .name = p[0..sp], .type = t });
        } else try pending.append(arena, p);
    }
    return out.items;
}

pub fn analyzeText(arena: Allocator, path: []const u8, src: []const u8) ![]const u8 {
    const s = try strip(arena, src);
    var pkg: []const u8 = "main";
    if (std.mem.indexOf(u8, s, "package ")) |p| {
        var e = p + "package ".len;
        while (e < s.len and (std.ascii.isAlphanumeric(s[e]) or s[e] == '_')) e += 1;
        pkg = s[p + "package ".len .. e];
    }
    const Param = struct { name: []const u8, type: []const u8, ctype: []const u8 };
    const Func = struct { name: []const u8, params: []const Param, returns: []const u8, creturns: []const u8, line: u32 };
    const Risk = struct { line: u32, kind: []const u8, detail: []const u8 };
    const structs = try collectStructs(arena, s);
    var funcs: std.ArrayList(Func) = .empty;
    var risks: std.ArrayList(Risk) = .empty;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '{') depth += 1 else if (s[i] == '}') depth -|= 1;
        if (depth != 0 or !std.mem.startsWith(u8, s[i..], "func ") or (i > 0 and s[i - 1] != '\n')) continue;
        const line: u32 = @intCast(std.mem.count(u8, s[0..i], "\n") + 1);
        var k = i + 5;
        while (k < s.len and s[k] == ' ') k += 1;
        if (k < s.len and s[k] == '(') continue; // method
        const ns = k;
        while (k < s.len and (std.ascii.isAlphanumeric(s[k]) or s[k] == '_')) k += 1;
        const name = s[ns..k];
        if (name.len == 0 or !std.ascii.isUpper(name[0])) continue;
        if (k < s.len and s[k] == '[') {
            try risks.append(arena, .{ .line = line, .kind = "generic", .detail = try std.fmt.allocPrint(arena, "{s} is generic; skipped", .{name}) });
            continue;
        }
        if (k >= s.len or s[k] != '(') continue;
        const close = std.mem.indexOfScalarPos(u8, s, k, ')') orelse continue;
        const plist = s[k + 1 .. close];
        const brace = std.mem.indexOfScalarPos(u8, s, close, '{') orelse continue;
        var res = std.mem.trim(u8, s[close + 1 .. brace], " \t\r\n");
        if (res.len >= 2 and res[0] == '(') res = res[1 .. res.len - 1];
        const params = try parseList(arena, plist, "arg");
        const results = try parseList(arena, res, "r");

        var ok = true;
        var ps: std.ArrayList(Param) = .empty;
        for (params) |p| {
            const d = if (std.mem.startsWith(u8, p.type, "...")) null else try dialectWith(arena, p.type, &structs);
            if (d == null) {
                try risks.append(arena, .{ .line = line, .kind = "type", .detail = try std.fmt.allocPrint(arena, "{s}: unsupported parameter type '{s}'; skipped", .{ name, p.type }) });
                ok = false;
                break;
            }
            try ps.append(arena, .{ .name = p.name, .type = d.?, .ctype = p.type });
        }
        if (!ok) continue;
        var rtypes: std.ArrayList([]const u8) = .empty;
        var rdial: std.ArrayList([]const u8) = .empty;
        for (results, 0..) |r, ri| {
            try rtypes.append(arena, r.type);
            if (std.mem.eql(u8, r.type, "error") and ri == results.len - 1) continue;
            const d = try dialectWith(arena, r.type, &structs) orelse {
                try risks.append(arena, .{ .line = line, .kind = "type", .detail = try std.fmt.allocPrint(arena, "{s}: unsupported result type '{s}'; skipped", .{ name, r.type }) });
                ok = false;
                break;
            };
            try rdial.append(arena, d);
        }
        if (!ok) continue;
        const returns = switch (rdial.items.len) {
            0 => "None",
            1 => rdial.items[0],
            else => try std.fmt.allocPrint(arena, "tuple[{s}]", .{try std.mem.join(arena, ", ", rdial.items)}),
        };
        try funcs.append(arena, .{ .name = name, .params = ps.items, .returns = returns, .creturns = try std.mem.join(arena, ",", rtypes.items), .line = line });
    }
    var aw: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .schema = "zig-anything/analyze@1", .lang = "go", .source = path, .module = pkg, .functions = funcs.items, .risks = risks.items }, .{}, &aw.writer);
    return aw.toOwnedSlice();
}

pub fn analyze(ctx: Ctx, source: []const u8) ![]const u8 {
    const src = try Io.Dir.cwd().readFileAlloc(ctx.io, source, ctx.arena, .limited(64 << 20));
    return analyzeText(ctx.arena, source, src);
}

// ------------------------------------------------------------ generation

fn driverDir(arena: Allocator, u: Unit) ![]const u8 {
    return std.fs.path.join(arena, &.{ unit_mod.root_dir, "units", u.name, "go" });
}

/// How a Go parameter type crosses za_call_v: the setter call and the
/// buffer space it needs (Go expressions), or null for the JSON path.
fn typedArg(arena: Allocator, t: []const u8, name: []const u8, i: usize) !?struct { set: []const u8, size: ?[]const u8 } {
    const ints = [_][]const u8{ "int", "int64", "int32", "int16", "int8", "rune" };
    const uints = [_][]const u8{ "uint", "uint64", "uint32", "uint16", "uint8", "byte" };
    for (ints) |x| if (std.mem.eql(u8, t, x)) return .{ .set = try std.fmt.allocPrint(arena, "zaB.setInt(zaB.arg({d}), int64({s}))", .{ i, name }), .size = null };
    for (uints) |x| if (std.mem.eql(u8, t, x)) return .{ .set = try std.fmt.allocPrint(arena, "zaB.setUint(zaB.arg({d}), uint64({s}))", .{ i, name }), .size = null };
    if (std.mem.eql(u8, t, "float64") or std.mem.eql(u8, t, "float32")) return .{ .set = try std.fmt.allocPrint(arena, "zaB.setF64(zaB.arg({d}), float64({s}))", .{ i, name }), .size = null };
    if (std.mem.eql(u8, t, "bool")) return .{ .set = try std.fmt.allocPrint(arena, "zaB.setBool(zaB.arg({d}), {s})", .{ i, name }), .size = null };
    if (std.mem.eql(u8, t, "string")) return .{ .set = try std.fmt.allocPrint(arena, "zaB.setStr(zaB.arg({d}), {s})", .{ i, name }), .size = try std.fmt.allocPrint(arena, "len({s}) + 7", .{name}) };
    if (std.mem.eql(u8, t, "[]float64")) return .{ .set = try std.fmt.allocPrint(arena, "zaB.setF64s(zaB.arg({d}), {s})", .{ i, name }), .size = try std.fmt.allocPrint(arena, "8*len({s}) + 7", .{name}) };
    for ([_][]const u8{ "[]int", "[]int64", "[]int32", "[]int16", "[]int8" }) |x| if (std.mem.eql(u8, t, x))
        return .{ .set = try std.fmt.allocPrint(arena, "zaSetInts(zaB, zaB.arg({d}), {s})", .{ i, name }), .size = try std.fmt.allocPrint(arena, "8*len({s}) + 7", .{name}) };
    if (std.mem.eql(u8, t, "[]string")) return .{ .set = try std.fmt.allocPrint(arena, "zaB.setStrs(zaB.arg({d}), {s})", .{ i, name }), .size = try std.fmt.allocPrint(arena, "zaStrsSize({s})", .{name}) };
    return null;
}

/// Direct conversion of a typed result (the ZaArg pointer `r`) to Go type
/// t, as `zaX(r, ...)`; see zaI64 & co. Null: the general path.
fn typedResult(arena: Allocator, t: []const u8, r: []const u8) !?[]const u8 {
    const table = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "int", "zaI64", ", 64" },    .{ "int64", "zaI64", ", 64" },  .{ "int32", "zaI64", ", 32" },
        .{ "int16", "zaI64", ", 16" },  .{ "int8", "zaI64", ", 8" },    .{ "rune", "zaI64", ", 32" },
        .{ "uint", "zaU64", ", 64" },   .{ "uint64", "zaU64", ", 64" }, .{ "uint32", "zaU64", ", 32" },
        .{ "uint16", "zaU64", ", 16" }, .{ "uint8", "zaU64", ", 8" },   .{ "byte", "zaU64", ", 8" },
        .{ "float64", "zaF64", "" },    .{ "float32", "zaF64", "" },    .{ "bool", "zaBool", "" },
        .{ "string", "zaStr", "" },
    };
    for (table) |e| if (std.mem.eql(u8, t, e[0])) return try std.fmt.allocPrint(arena, "{s}({s}{s})", .{ e[1], r, e[2] });
    return null;
}

/// The za_call_v part of a wrapper function (nothing when a parameter
/// keeps the JSON path). Code 3 falls through to the JSON code after it.
fn typedBlock(arena: Allocator, w: *Io.Writer, f: unit_mod.Function, id: u32, values: []const []const u8, has_err: bool) !void {
    var sets: std.ArrayList([]const u8) = .empty;
    var sizes: std.ArrayList([]const u8) = .empty;
    for (f.params, 0..) |p, i| {
        const t = try typedArg(arena, p.ctype orelse "int", p.name, i) orelse return;
        try sets.append(arena, t.set);
        if (t.size) |z| try sizes.append(arena, z);
    }
    const data = if (sizes.items.len == 0) "0" else try std.mem.join(arena, " + ", sizes.items);
    try w.print("\tif zaTyped() {{\n\t\tzaB := zaGet({d}, {s})\n", .{ f.params.len, data });
    for (sets.items) |x| try w.print("\t\t{s}\n", .{x});
    try w.print("\t\tzaRc := zaB.call({d})\n", .{id});
    const nil_err: []const u8 = if (has_err) ", nil" else "";
    if (values.len == 0) {
        try w.print("\t\tif zaRc == 0 {{\n\t\t\tzaPut(zaB)\n\t\t\treturn{s}\n\t\t}}\n", .{if (has_err) " nil" else ""});
    } else if (values.len == 1) {
        const t = values[0];
        if (try typedResult(arena, t, "zaB.out()")) |get| {
            try w.print("\t\tif zaRc == 0 {{\n\t\t\tif zaV, zaOk := {s}; zaOk {{\n\t\t\t\tzaPut(zaB)\n\t\t\t\treturn {s}(zaV){s}\n\t\t\t}}\n\t\t}}\n", .{ get, t, nil_err });
        } else if (std.mem.startsWith(u8, t, "[]")) if (try typedResult(arena, t[2..], "&zaIt[zaI]")) |get| {
            try w.print("\t\tif zaRc == 0 && zaB.out().tag == 7 {{\n\t\t\tzaIt := zaItems(zaB.out())\n\t\t\tzaS := make({s}, len(zaIt))\n\t\t\tzaAll := true\n\t\t\tfor zaI := range zaIt {{\n\t\t\t\tzaX, zaOk := {s}\n\t\t\t\tif !zaOk {{\n\t\t\t\t\tzaAll = false\n\t\t\t\t\tbreak\n\t\t\t\t}}\n\t\t\t\tzaS[zaI] = {s}(zaX)\n\t\t\t}}\n\t\t\tif zaAll {{\n\t\t\t\tzaPut(zaB)\n\t\t\t\treturn zaS{s}\n\t\t\t}}\n\t\t}}\n", .{ t, get, t[2..], nil_err });
        };
    } else {
        var gets: std.ArrayList([]const u8) = .empty;
        for (values, 0..) |t, i| {
            const g = try typedResult(arena, t, try std.fmt.allocPrint(arena, "&zaIt[{d}]", .{i})) orelse break;
            try gets.append(arena, g);
        }
        if (gets.items.len == values.len) {
            try w.print("\t\tif zaRc == 0 && zaB.out().tag == 10 && zaB.out().n == {d} {{\n\t\t\tzaIt := zaItems(zaB.out())\n", .{values.len});
            var oks: std.ArrayList(u8) = .empty;
            var vals: std.ArrayList(u8) = .empty;
            for (gets.items, values, 0..) |g, t, i| {
                try w.print("\t\t\tzaV{d}, zaOk{d} := {s}\n", .{ i, i, g });
                if (i > 0) {
                    try oks.appendSlice(arena, " && ");
                    try vals.appendSlice(arena, ", ");
                }
                try oks.print(arena, "zaOk{d}", .{i});
                try vals.print(arena, "{s}(zaV{d})", .{ t, i });
            }
            try w.print("\t\t\tif {s} {{\n\t\t\t\tzaPut(zaB)\n\t\t\t\treturn {s}{s}\n\t\t\t}}\n\t\t}}\n", .{ oks.items, vals.items, nil_err });
        }
    }
    try w.writeAll("\t\tif zaRc != 3 {\n");
    var outs: std.ArrayList(u8) = .empty;
    var rets: std.ArrayList(u8) = .empty;
    for (values, 0..) |t, i| {
        try w.print("\t\t\tvar zaT{d} {s}\n", .{ i, t });
        if (i > 0) {
            try outs.appendSlice(arena, ", ");
            try rets.appendSlice(arena, ", ");
        }
        try outs.print(arena, "&zaT{d}", .{i});
        try rets.print(arena, "zaT{d}", .{i});
    }
    const out_list = if (values.len == 0) "nil" else try std.fmt.allocPrint(arena, "[]any{{{s}}}", .{outs.items});
    if (has_err) {
        const sep: []const u8 = if (values.len > 0) ", " else "";
        try w.print("\t\t\tzaErr := zaB.finish(zaRc, \"{s}\", {s})\n\t\t\treturn {s}{s}zaErr\n", .{ f.name, out_list, rets.items, sep });
    } else {
        try w.print("\t\t\tif zaErr := zaB.finish(zaRc, \"{s}\", {s}); zaErr != nil {{\n\t\t\t\tpanic(zaErr.Error())\n\t\t\t}}\n", .{ f.name, out_list });
        try w.print("\t\t\treturn{s}{s}\n", .{ if (values.len > 0) " " else "", rets.items });
    }
    try w.writeAll("\t\t}\n\t\tzaPut(zaB)\n\t}\n");
}

/// Typed wrapper functions with the original signatures.
fn wrapperFuncs(arena: Allocator, u: Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    // Same order as bridge.zig (za_fn_name checks it at run time).
    try w.writeAll("\nvar functionNames = []string{");
    for (u.functions, 0..) |f, i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("\"{s}\"", .{f.name});
    }
    try w.writeAll("}\n");
    for (u.functions, 0..) |f, fi| {
        var results: std.ArrayList([]const u8) = .empty;
        if (f.creturns) |cr| if (cr.len > 0) {
            var it = std.mem.splitScalar(u8, cr, ',');
            while (it.next()) |r| try results.append(arena, r);
        };
        const has_err = results.items.len > 0 and std.mem.eql(u8, results.items[results.items.len - 1], "error");
        const values = results.items[0 .. results.items.len - @intFromBool(has_err)];
        try w.print("\n// {s} calls the Zig port.\nfunc {s}(", .{ f.name, f.name });
        for (f.params, 0..) |p, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{s} {s}", .{ p.name, p.ctype orelse "int" });
        }
        try w.writeAll(")");
        if (results.items.len == 1) try w.print(" {s}", .{results.items[0]}) else if (results.items.len > 1) try w.print(" ({s})", .{try std.mem.join(arena, ", ", results.items)});
        try w.writeAll(" {\n");
        try typedBlock(arena, w, f, @intCast(fi), values, has_err);
        for (values, 0..) |t, i| try w.print("\tvar r{d} {s}\n", .{ i, t });
        var args: std.ArrayList(u8) = .empty;
        for (f.params, 0..) |p, i| {
            if (i > 0) try args.appendSlice(arena, ", ");
            try args.appendSlice(arena, p.name);
        }
        var outs: std.ArrayList(u8) = .empty;
        for (values, 0..) |_, i| {
            if (i > 0) try outs.appendSlice(arena, ", ");
            try outs.print(arena, "&r{d}", .{i});
        }
        var rets: std.ArrayList(u8) = .empty;
        for (values, 0..) |_, i| {
            if (i > 0) try rets.appendSlice(arena, ", ");
            try rets.print(arena, "r{d}", .{i});
        }
        const out_list = if (values.len == 0) "nil" else try std.fmt.allocPrint(arena, "[]any{{{s}}}", .{outs.items});
        if (has_err) {
            const sep: []const u8 = if (values.len > 0) ", " else "";
            try w.print("\tif err := call(\"{s}\", []any{{{s}}}, {s}); err != nil {{\n\t\treturn {s}{s}err\n\t}}\n\treturn {s}{s}nil\n}}\n", .{ f.name, args.items, out_list, rets.items, sep, rets.items, sep });
        } else {
            try w.print("\tmustCall(\"{s}\", []any{{{s}}}, {s})\n", .{ f.name, args.items, out_list });
            if (values.len > 0) try w.print("\treturn {s}\n", .{rets.items});
            try w.writeAll("}\n");
        }
    }
    return aw.toOwnedSlice();
}

fn wrapperSource(arena: Allocator, u: Unit, lib_dir: []const u8, decls: []const u8) ![]const u8 {
    var s = try std.mem.replaceOwned(u8, arena, lang_mod.go_wrapper, "__FUNCS__", try std.mem.concat(arena, u8, &.{ decls, try wrapperFuncs(arena, u) }));
    s = try std.mem.replaceOwned(u8, arena, s, "__LIBDIR__", lib_dir);
    s = try std.mem.replaceOwned(u8, arena, s, "__LIB_BASE__", u.lib_base);
    return std.mem.replaceOwned(u8, arena, s, "__UNIT__", u.name);
}

fn sourceDecls(ctx: Ctx, u: Unit) ![]const u8 {
    const src = Io.Dir.cwd().readFileAlloc(ctx.io, u.source, ctx.arena, .limited(64 << 20)) catch return "";
    return structDecls(ctx.arena, src);
}

fn codecSource(arena: Allocator, pkg: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, arena, lang_mod.go_driver, "__PKG__", pkg);
}

fn mainSource(arena: Allocator, u: Unit, import_path: []const u8) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    try aw.writer.print("// Generated by zig-anything. Do not edit.\npackage main\n\nimport (\n\tunit \"{s}\"\n\t\"zadriver/za\"\n)\n\nfunc main() {{\n\tza.Serve(map[string]any{{\n", .{import_path});
    for (u.functions) |f| try aw.writer.print("\t\t\"{s}\": unit.{s},\n", .{ f.name, f.name });
    try aw.writer.writeAll("\t})\n}\n");
    return aw.toOwnedSlice();
}

fn benchSource(arena: Allocator, u: Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("// Generated by zig-anything. Do not edit.\npackage main\n\nimport (\n\t\"fmt\"\n\t\"os\"\n\t\"strconv\"\n\n\torig \"zadriver/orig\"\n\tport \"zadriver/port\"\n\t\"zadriver/za\"\n)\n\n");
    try w.writeAll("func main() {\n\t// bench <unit.json> <cases.jsonl> <ms>\n\tif len(os.Args) != 4 {\n\t\tfmt.Fprintln(os.Stderr, \"usage: bench <unit.json> <cases.jsonl> <ms>\")\n\t\tos.Exit(2)\n\t}\n\tms, _ := strconv.Atoi(os.Args[3])\n");
    try w.writeAll("\to := map[string]any{\n");
    for (u.functions) |f| try w.print("\t\t\"{s}\": orig.{s},\n", .{ f.name, f.name });
    try w.writeAll("\t}\n\tp := map[string]any{\n");
    for (u.functions) |f| try w.print("\t\t\"{s}\": port.{s},\n", .{ f.name, f.name });
    try w.writeAll("\t}\n\tif err := za.Bench(o, p, os.Args[2], ms, za.Stats{Read: port.ZaStats, Reset: port.ZaStatsReset}); err != nil {\n\t\tfmt.Fprintln(os.Stderr, err)\n\t\tos.Exit(1)\n\t}\n}\n");
    return aw.toOwnedSlice();
}

fn write(ctx: Ctx, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try Io.Dir.cwd().createDirPath(ctx.io, d);
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data });
}

/// Writes the driver module and the caller-facing wrapper package.
pub fn writeDriver(ctx: Ctx, u: Unit) !void {
    const d = try driverDir(ctx.arena, u);
    const j = struct {
        fn p(a: Allocator, base: []const u8, rel: []const u8) ![]const u8 {
            return std.fs.path.join(a, &.{ base, rel });
        }
    }.p;
    try write(ctx, try j(ctx.arena, d, "go.mod"), "module zadriver\n\ngo 1.21\n");
    try write(ctx, try j(ctx.arena, d, "za/codec.go"), try codecSource(ctx.arena, "za"));
    try write(ctx, try j(ctx.arena, d, "cmd/original/main.go"), try mainSource(ctx.arena, u, "zadriver/orig"));
    try write(ctx, try j(ctx.arena, d, "cmd/port/main.go"), try mainSource(ctx.arena, u, "zadriver/port"));
    try write(ctx, try j(ctx.arena, d, "za/bench.go"), lang_mod.go_bench);
    try write(ctx, try j(ctx.arena, d, "cmd/bench/main.go"), try benchSource(ctx.arena, u));
    try write(ctx, try j(ctx.arena, d, "run.sh"), "#!/bin/sh\n# Runs the driver binary for a mode: run.sh <original|port|bench> <unit.json>\nd=$(dirname \"$0\")\nm=$1\nshift\nexec \"$d/bin/$m\" \"$@\"\n");
    // Caller-facing wrapper: library path relative to the package folder.
    const wdir = std.fs.path.dirname(u.wrapper).?;
    try write(ctx, u.wrapper, try wrapperSource(ctx.arena, u, "${SRCDIR}/../../zig-out/lib", try sourceDecls(ctx, u)));
    try write(ctx, try j(ctx.arena, wdir, "codec.go"), try codecSource(ctx.arena, "zigport"));
}

fn goEnv() []const [2][]const u8 {
    return &.{ .{ "GOWORK", "off" }, .{ "GOFLAGS", "-mod=mod" }, .{ "CGO_ENABLED", "1" } };
}

fn goBuild(ctx: Ctx, dir: []const u8, out: []const u8, pkg: []const u8) !void {
    const r = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ "go", "build", "-o", out, pkg }, .cwd = dir, .env = goEnv() }) catch |e| switch (e) {
        error.CommandNotFound => {
            try ctx.err.writeAll("error: cannot run go (install Go 1.21+)\n");
            return error.Reported;
        },
        else => return e,
    };
    if (!r.ok()) {
        try ctx.err.print("error: go build {s} failed\n{s}\n", .{ pkg, r.stderr });
        return error.Reported;
    }
}

/// Copies the current original into the driver and builds bin/original.
pub fn driverArgv(ctx: Ctx, u: Unit) ![]const []const u8 {
    const d = try driverDir(ctx.arena, u);
    const src = try Io.Dir.cwd().readFileAlloc(ctx.io, u.source, ctx.arena, .limited(64 << 20));
    try write(ctx, try std.fs.path.join(ctx.arena, &.{ d, "orig", std.fs.path.basename(u.source) }), src);
    try goBuild(ctx, d, "bin/original", "./cmd/original");
    return ctx.arena.dupe([]const u8, &.{ "sh", try std.fs.path.join(ctx.arena, &.{ d, "run.sh" }) });
}

/// After `zig build`: regenerate the driver's port package with the
/// absolute library path and build bin/port.
pub fn afterBuild(ctx: Ctx, u: Unit) !void {
    const d = try driverDir(ctx.arena, u);
    const lib = try scaffold.libPath(ctx.arena, u, .native);
    const abs = try Io.Dir.cwd().realPathFileAlloc(ctx.io, std.fs.path.dirname(lib).?, ctx.arena);
    try write(ctx, try std.fs.path.join(ctx.arena, &.{ d, "port", "zigport.go" }), try wrapperSource(ctx.arena, u, abs, try sourceDecls(ctx, u)));
    try write(ctx, try std.fs.path.join(ctx.arena, &.{ d, "port", "codec.go" }), try codecSource(ctx.arena, "zigport"));
    try goBuild(ctx, d, "bin/port", "./cmd/port");
    // bench needs the original too; it is copied there by `record`.
    const orig = try std.fs.path.join(ctx.arena, &.{ d, "orig", std.fs.path.basename(u.source) });
    if (Io.Dir.cwd().statFile(ctx.io, orig, .{})) |_| {
        try goBuild(ctx, d, "bin/bench", "./cmd/bench");
    } else |_| {}
}

test "go analysis: grouped params, results, methods and unsupported types" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try analyzeText(a, "m.go",
        \\package mathx
        \\
        \\import "errors"
        \\
        \\// Clamp limits x. func Fake() {
        \\func Clamp(x, lo, hi int) int { return x }
        \\func Mean(xs []float64) (float64, error) { return 0, errors.New("x") }
        \\func DivMod(a, b int) (q, r int) { return }
        \\func (t T) Method() int { return 1 }
        \\func private() int { return 1 }
        \\func Ptr(p *int) int { return 0 }
        \\func Words(s string) []string { s := "func Bad() {"; return nil }
    );
    const R = struct { module: []const u8, functions: []const struct { name: []const u8, returns: []const u8, creturns: []const u8, params: []const struct { name: []const u8, type: []const u8, ctype: []const u8 } } };
    const r = try std.json.parseFromSliceLeaky(R, a, json, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("mathx", r.module);
    try std.testing.expectEqual(@as(usize, 4), r.functions.len);
    try std.testing.expectEqualStrings("hi", r.functions[0].params[2].name);
    try std.testing.expectEqualStrings("int", r.functions[0].params[2].ctype);
    try std.testing.expectEqualStrings("float", r.functions[1].returns);
    try std.testing.expectEqualStrings("float64,error", r.functions[1].creturns);
    try std.testing.expectEqualStrings("tuple[i64, i64]", r.functions[2].returns);
    try std.testing.expectEqualStrings("list[str]", r.functions[3].returns);
}
