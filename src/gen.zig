//! Deterministic edge-case generator for unit recording.
//!
//! Parameter types use a small dialect that covers Python annotations, C
//! types and TypeScript/JSDoc types:
//!   int  i8..i64  u8..u64  float  num  str  bool  bytes  None  any
//!   list[T]  T[]  Array<T>  dict[str, T]  tuple[T, ...]  Optional[T]  T | None  T?
//! `num` (the default for a parameter without a type) gives floats, and an
//! integer every fourth case.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Type = union(enum) {
    int: struct { bits: u16 = 64, signed: bool = true },
    float,
    num,
    str,
    bool,
    bytes,
    none,
    any,
    list: *const Type,
    dict: *const Type,
    tuple: []const Type,
    optional: *const Type,
    /// A struct / record with fixed field names: `{x: float, y: float}`.
    /// Encoded as a JSON object with exactly these keys.
    record: []const Field,

    pub const Field = struct { name: []const u8, type: Type };

    pub fn format(self: Type, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .int => |i| if (i.bits == 64 and i.signed) try w.writeAll("int") else try w.print("{c}{d}", .{ @as(u8, if (i.signed) 'i' else 'u'), i.bits }),
            .list => |e| try w.print("list[{f}]", .{e.*}),
            .dict => |e| try w.print("dict[str, {f}]", .{e.*}),
            .optional => |e| try w.print("{f}?", .{e.*}),
            .tuple => |ts| {
                try w.writeAll("tuple[");
                for (ts, 0..) |x, i| {
                    if (i > 0) try w.writeAll(", ");
                    try w.print("{f}", .{x});
                }
                try w.writeAll("]");
            },
            .record => |fs| {
                try w.writeAll("{");
                for (fs, 0..) |f, i| {
                    if (i > 0) try w.writeAll(", ");
                    try w.print("{s}: {f}", .{ f.name, f.type });
                }
                try w.writeAll("}");
            },
            else => try w.writeAll(@tagName(self)),
        }
    }
};

pub fn parseType(arena: Allocator, text: []const u8) Allocator.Error!Type {
    var p: TypeParser = .{ .src = text, .arena = arena };
    const ty = p.union_() catch return .any;
    p.skipSpace();
    if (p.pos != text.len) return .any;
    return ty;
}

const TypeParser = struct {
    src: []const u8,
    pos: usize = 0,
    arena: Allocator,

    const Err = error{ Bad, OutOfMemory };

    fn skipSpace(p: *TypeParser) void {
        while (p.pos < p.src.len and p.src[p.pos] == ' ') p.pos += 1;
    }

    fn eat(p: *TypeParser, c: u8) bool {
        p.skipSpace();
        if (p.pos < p.src.len and p.src[p.pos] == c) {
            p.pos += 1;
            return true;
        }
        return false;
    }

    fn box(p: *TypeParser, t: Type) Err!*const Type {
        const b = try p.arena.create(Type);
        b.* = t;
        return b;
    }

    fn union_(p: *TypeParser) Err!Type {
        var t = try p.postfix();
        var optional = false;
        while (p.eat('|')) {
            const other = try p.postfix();
            if (other == .none) optional = true else if (t == .none) t = other else t = .any;
        }
        return if (optional) .{ .optional = try p.box(t) } else t;
    }

    fn postfix(p: *TypeParser) Err!Type {
        var t = try p.atom();
        while (true) {
            p.skipSpace();
            if (std.mem.startsWith(u8, p.src[p.pos..], "[]")) {
                p.pos += 2;
                // Box first: `t = .{ .list = box(t) }` would read `t` while
                // the result is being written into it.
                const inner = try p.box(t);
                t = .{ .list = inner };
            } else if (p.eat('?')) {
                const inner = try p.box(t);
                t = .{ .optional = inner };
            } else break;
        }
        return t;
    }

    fn args(p: *TypeParser, open: u8, close: u8) Err![]Type {
        if (!p.eat(open)) return error.Bad;
        var list: std.ArrayList(Type) = .empty;
        while (true) {
            try list.append(p.arena, try p.union_());
            if (p.eat(',')) continue;
            if (p.eat(close)) break;
            return error.Bad;
        }
        return list.toOwnedSlice(p.arena);
    }

    /// `{name: type, ...}`
    fn record(p: *TypeParser) Err!Type {
        var fields: std.ArrayList(Type.Field) = .empty;
        if (p.eat('}')) return .{ .record = &.{} };
        while (true) {
            p.skipSpace();
            const s = p.pos;
            while (p.pos < p.src.len and (std.ascii.isAlphanumeric(p.src[p.pos]) or p.src[p.pos] == '_')) p.pos += 1;
            const name = p.src[s..p.pos];
            if (name.len == 0 or !p.eat(':')) return error.Bad;
            try fields.append(p.arena, .{ .name = name, .type = try p.union_() });
            if (p.eat(',')) continue;
            if (p.eat('}')) break;
            return error.Bad;
        }
        return .{ .record = try fields.toOwnedSlice(p.arena) };
    }

    fn atom(p: *TypeParser) Err!Type {
        p.skipSpace();
        if (p.eat('{')) return p.record();
        const start = p.pos;
        while (p.pos < p.src.len and (std.ascii.isAlphanumeric(p.src[p.pos]) or p.src[p.pos] == '_' or p.src[p.pos] == '.')) p.pos += 1;
        var name = p.src[start..p.pos];
        if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| name = name[dot + 1 ..]; // typing.List
        if (name.len == 0) return error.Bad;
        p.skipSpace();
        const generic_open: ?u8 = if (p.pos < p.src.len and (p.src[p.pos] == '[' and !std.mem.startsWith(u8, p.src[p.pos..], "[]"))) '[' else if (p.pos < p.src.len and p.src[p.pos] == '<') '<' else null;
        if (generic_open) |open| {
            const close: u8 = if (open == '[') ']' else '>';
            const xs = try p.args(open, close);
            if (eqlAny(name, &.{ "list", "List", "Sequence", "Iterable", "Array", "ReadonlyArray", "set", "Set", "frozenset" })) {
                return .{ .list = try p.box(if (xs.len > 0) xs[0] else .any) };
            }
            if (eqlAny(name, &.{ "dict", "Dict", "Mapping", "Record", "Map" })) {
                return .{ .dict = try p.box(if (xs.len > 1) xs[1] else .any) };
            }
            if (eqlAny(name, &.{ "tuple", "Tuple" })) return .{ .tuple = xs };
            if (eqlAny(name, &.{"Optional"})) return .{ .optional = try p.box(if (xs.len > 0) xs[0] else .any) };
            return .any;
        }
        if (eqlAny(name, &.{ "int", "integer", "bigint", "long", "Integer" })) return .{ .int = .{} };
        if (eqlAny(name, &.{ "float", "double", "f64", "f32", "Float", "Double" })) return .float;
        if (eqlAny(name, &.{ "number", "num", "Number", "real" })) return .num;
        if (eqlAny(name, &.{ "str", "string", "String", "char_p" })) return .str;
        if (eqlAny(name, &.{ "bool", "boolean", "Boolean", "_Bool" })) return .bool;
        if (eqlAny(name, &.{ "bytes", "bytearray", "Uint8Array", "Buffer" })) return .bytes;
        if (eqlAny(name, &.{ "None", "null", "undefined", "void", "NoneType" })) return .none;
        if (eqlAny(name, &.{ "list", "List", "Array", "array" })) return .{ .list = try p.box(.any) };
        if (eqlAny(name, &.{ "dict", "Dict", "object", "Object" })) return .{ .dict = try p.box(.any) };
        if (eqlAny(name, &.{ "tuple", "Tuple" })) return .{ .list = try p.box(.any) };
        if (name.len >= 2 and (name[0] == 'i' or name[0] == 'u')) {
            if (std.fmt.parseInt(u16, name[1..], 10)) |bits| {
                if (bits >= 1 and bits <= 64) return .{ .int = .{ .bits = bits, .signed = name[0] == 'i' } };
            } else |_| {}
        }
        return .any;
    }
};

fn eqlAny(s: []const u8, opts: []const []const u8) bool {
    for (opts) |o| if (std.mem.eql(u8, s, o)) return true;
    return false;
}

// ---------------------------------------------------------------- corpora

const int_corpus = [_]i64{
    0,                 1,                    -1,                   2,    -2,   3,     7,       -7,         10,            -10,
    100,               255,                  256,                  -128, 1000, 65535, 1 << 31, -(1 << 31), (1 << 31) - 1, 9007199254740992,
    -9007199254740993, std.math.maxInt(i64), std.math.minInt(i64), 42,   -42,  12345,
};

const float_corpus = [_]f64{
    0.0,                -0.0,   1.0,   -1.0, 0.5,  0.25,        0.1,     0.2,  1.0 / 3.0, 2.0 / 3.0,         0.999,
    1e-7,               1e-300, 1e300, 2.5,  -2.5, 0.5 + 1e-12, 123.456, 1e16, -1e-5,     std.math.nan(f64), std.math.inf(f64),
    -std.math.inf(f64),
};

const str_corpus = [_][]const u8{
    "",
    "a",
    "hello",
    "Hello World",
    "stra\u{df}e", // ß
    "\u{130}stanbul", // İ
    "\u{131}d", // ı
    "\u{212a}elvin", // KELVIN SIGN
    "\u{17f}tar", // long s
    "\u{663}\u{664}", // Arabic-Indic digits ٣٤
    "a\u{2028}b", // LINE SEPARATOR
    "\u{39f}\u{394}\u{39f}\u{3a3}", // ΟΔΟΣ: final sigma when lowered
    "hi \u{1f600}",
    "  padded  ",
    "tab\tsep",
    "multi\nline",
    "comma,separated,values",
    "MiXeD_CaSe-123",
    "0",
    "-1.5",
    "\u{e9}t\u{e9}",
    "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", // ZWJ family
    "it's",
    "say \"hi\" now",
    "back\\slash",
    "trailing\\",
    "$HOME `cmd` ~user",
    "{\"k\": [1, null]}",
    "'quoted words' and \"more\"",
    "unmatched \"quote",
};

const bytes_corpus = [_][]const u8{ "", "\x00", "abc", "\xff\xfe", "\x00\x01\x02\x7f\x80" };

pub const Generator = struct {
    arena: Allocator,
    prng: std.Random.DefaultPrng,

    pub fn init(arena: Allocator, seed: u64) Generator {
        return .{ .arena = arena, .prng = .init(seed) };
    }

    fn rand(g: *Generator) std.Random {
        return g.prng.random();
    }

    /// Value for case `i`, parameter `j`. The first cases walk the corpus
    /// (offset by parameter so arguments do not move in lockstep); later
    /// cases draw random values.
    pub fn value(g: *Generator, ty: Type, i: usize, j: usize) Allocator.Error!Value {
        const k = i + j * 7;
        switch (ty) {
            .none => return .null,
            .bool => return .{ .bool = (k % 2) == 1 },
            .int => |it| return .{ .integer = g.int(it.bits, it.signed, k) },
            .float => return .{ .float = g.float(k) },
            .num => return if (i % 4 == 3) .{ .integer = g.int(32, true, k) } else .{ .float = g.float(k) },
            .str => return .{ .string = try g.str(k) },
            .bytes => {
                const b = if (k < bytes_corpus.len * 2) bytes_corpus[k % bytes_corpus.len] else try g.randomBytes();
                var obj: std.json.ObjectMap = .empty;
                var buf: std.ArrayList(u8) = .empty;
                const enc = std.base64.standard.Encoder;
                try buf.resize(g.arena, enc.calcSize(b.len));
                _ = enc.encode(buf.items, b);
                try obj.put(g.arena, "$bytes", .{ .string = buf.items });
                return .{ .object = obj };
            },
            .optional => |inner| return if (k % 5 == 4) .null else g.value(inner.*, i, j),
            .list => |elem| {
                const lens = [_]usize{ 0, 1, 2, 3, 5 };
                const n = if (k < lens.len) lens[k] else g.rand().uintLessThan(usize, 6);
                var arr: std.json.Array = .init(g.arena);
                for (0..n) |x| try arr.append(try g.value(elem.*, i + x + 1, j + x));
                return .{ .array = arr };
            },
            .dict => |elem| {
                const n = if (k < 4) k else g.rand().uintLessThan(usize, 4);
                var obj: std.json.ObjectMap = .empty;
                for (0..n) |x| {
                    const key = try std.fmt.allocPrint(g.arena, "{s}{d}", .{ if (x % 2 == 0) "k" else "key_", x });
                    try obj.put(g.arena, key, try g.value(elem.*, i + x + 1, j + x));
                }
                return .{ .object = obj };
            },
            .tuple => |ts| {
                var arr: std.json.Array = .init(g.arena);
                for (ts, 0..) |x, n| try arr.append(try g.value(x, i, j + n));
                var obj: std.json.ObjectMap = .empty;
                try obj.put(g.arena, "$tuple", .{ .array = arr });
                return .{ .object = obj };
            },
            .record => |fs| {
                var obj: std.json.ObjectMap = .empty;
                for (fs, 0..) |f, n| try obj.put(g.arena, f.name, try g.value(f.type, i, j + n + 1));
                return .{ .object = obj };
            },
            .any => return switch (k % 5) {
                0 => .{ .integer = g.int(32, true, k) },
                1 => .{ .float = g.float(k) },
                2 => .{ .string = try g.str(k) },
                3 => .{ .bool = k % 2 == 0 },
                else => .null,
            },
        }
    }

    fn int(g: *Generator, bits: u16, signed: bool, k: usize) i64 {
        const lo: i128 = if (signed) -(@as(i128, 1) << @intCast(bits - 1)) else 0;
        const hi: i128 = if (signed) (@as(i128, 1) << @intCast(bits - 1)) - 1 else (@as(i128, 1) << @intCast(bits)) - 1;
        const hi64: i128 = @min(hi, std.math.maxInt(i64));
        if (k < int_corpus.len * 2) {
            const c = int_corpus[k % int_corpus.len];
            if (c >= lo and c <= hi64) return c;
            return @intCast(if (c < lo) lo else hi64);
        }
        // Random: small numbers most of the time, full range sometimes.
        const r = g.rand();
        if (r.uintLessThan(u8, 4) != 0) {
            const v = r.intRangeAtMost(i64, -1000, 1000);
            return @intCast(std.math.clamp(@as(i128, v), lo, hi64));
        }
        return @intCast(std.math.clamp(@as(i128, r.int(i64)), lo, hi64));
    }

    fn float(g: *Generator, k: usize) f64 {
        if (k < float_corpus.len * 2) return float_corpus[k % float_corpus.len];
        const r = g.rand();
        return switch (r.uintLessThan(u8, 4)) {
            0, 1 => r.float(f64),
            2 => (r.float(f64) - 0.5) * 2000.0,
            else => @round(r.float(f64) * 1000.0) / 8.0,
        };
    }

    fn str(g: *Generator, k: usize) Allocator.Error![]const u8 {
        if (k < str_corpus.len * 2) return str_corpus[k % str_corpus.len];
        const r = g.rand();
        const pieces = [_][]const u8{ "a", "b", "Z", " ", "1", "_", "-", ".", "\u{e9}", "\u{df}", "\u{3c3}", "\u{1f600}", "\t", "x", "Q" };
        var out: std.ArrayList(u8) = .empty;
        const n = r.uintLessThan(usize, 12);
        for (0..n) |_| try out.appendSlice(g.arena, pieces[r.uintLessThan(usize, pieces.len)]);
        return out.toOwnedSlice(g.arena);
    }

    fn randomBytes(g: *Generator) Allocator.Error![]const u8 {
        const r = g.rand();
        const out = try g.arena.alloc(u8, r.uintLessThan(usize, 10));
        r.bytes(out);
        return out;
    }

    /// Arguments for `count` cases. When two neighbouring parameters are both
    /// strings, half of the cases derive the second from the first.
    pub fn cases(g: *Generator, params: []const Type, count: usize) Allocator.Error![]std.json.Array {
        const out = try g.arena.alloc(std.json.Array, count);
        for (0..count) |i| {
            var arr: std.json.Array = .init(g.arena);
            for (params, 0..) |p, j| {
                if (j > 0 and p == .str and params[j - 1] == .str and g.rand().boolean()) {
                    const prev = arr.items[j - 1].string;
                    const cut = if (prev.len == 0) 0 else g.rand().uintLessThan(usize, prev.len + 1);
                    // Keep UTF-8 valid: move the cut to a code point boundary.
                    var c = cut;
                    while (c > 0 and c < prev.len and prev[c] & 0xC0 == 0x80) c -= 1;
                    try arr.append(.{ .string = prev[0..c] });
                } else {
                    try arr.append(try g.value(p, i, j));
                }
            }
            out[i] = arr;
        }
        return out;
    }
};

const testing = std.testing;

fn typeText(arena: Allocator, s: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{f}", .{try parseType(arena, s)});
}

test "type dialect" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("int", try typeText(a, "int"));
    try testing.expectEqualStrings("float", try typeText(a, "float"));
    try testing.expectEqualStrings("list[int]", try typeText(a, "List[int]"));
    try testing.expectEqualStrings("list[str]", try typeText(a, "string[]"));
    try testing.expectEqualStrings("list[num]", try typeText(a, "Array<number>"));
    try testing.expectEqualStrings("dict[str, float]", try typeText(a, "dict[str, float]"));
    try testing.expectEqualStrings("int?", try typeText(a, "Optional[int]"));
    try testing.expectEqualStrings("str?", try typeText(a, "str | None"));
    try testing.expectEqualStrings("tuple[int, str]", try typeText(a, "tuple[int, str]"));
    try testing.expectEqualStrings("u8", try typeText(a, "u8"));
    try testing.expectEqualStrings("list[float]", try typeText(a, "typing.Sequence[float]"));
    try testing.expectEqualStrings("any", try typeText(a, "SomeClass"));
    try testing.expectEqualStrings("any", try typeText(a, "[[["));
}

test "generation is deterministic and respects int width" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const params = [_]Type{ .{ .int = .{ .bits = 8, .signed = false } }, .str, .str, .num };
    var g1: Generator = .init(a, 7);
    var g2: Generator = .init(a, 7);
    const c1 = try g1.cases(&params, 120);
    const c2 = try g2.cases(&params, 120);
    for (c1, c2) |x, y| {
        const xs = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(Value{ .array = x }, .{})});
        const ys = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(Value{ .array = y }, .{})});
        try testing.expectEqualStrings(xs, ys);
        const v = x.items[0].integer;
        try testing.expect(v >= 0 and v <= 255);
        try testing.expect(std.unicode.utf8ValidateSlice(x.items[2].string));
    }
    // `num` gives an integer every fourth case.
    try testing.expect(c1[3].items[3] == .integer);
    try testing.expect(c1[0].items[3] == .float);
}

test "record types" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try parseType(a, "{x: float, tags: list[str], id: int?}");
    try std.testing.expect(t == .record);
    try std.testing.expectEqual(@as(usize, 3), t.record.len);
    try std.testing.expectEqualStrings("tags", t.record[1].name);
    var aw: std.Io.Writer.Allocating = .init(a);
    try aw.writer.print("{f}", .{t});
    try std.testing.expectEqualStrings("{x: float, tags: list[str], id: int?}", aw.written());
    var g: Generator = .init(a, 1);
    const v = try g.value(t, 0, 0);
    try std.testing.expect(v == .object and v.object.count() == 3 and v.object.get("x").? == .float);
}
