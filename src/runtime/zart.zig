//! zart: the zig-anything runtime that every Zig port links.
//!
//! A port is a plain Zig file (`port.zig`) with `pub fn`s. The generated
//! `bridge.zig` turns them into one C ABI entry point:
//!
//!   za_call(name, name_len, args_json, args_len, *out_len) -> result_json
//!   za_free(ptr, len)        za_alloc(len) -> ptr        za_abi_version() -> u32
//!
//! `args_json` is a JSON array in the zig-anything value codec. The result is
//! `{"ok": <value>}` or `{"err": {"type": "<name>", "message": "<text>"}}`.
//!
//! Value codec (JSON plus marker objects):
//!   {"$nan":1}  {"$inf":1}  {"$inf":-1}  {"$negzero":1}
//!   {"$int":"123456789012345678901"}   integers beyond ±2^53
//!   {"$bytes":"<base64>"}               byte strings
//!   {"$tuple":[...]}                    fixed tuples (Python tuple)
//!   {"$undef":1}                        JavaScript undefined
//!   {"$map":[[k,v],...]}  {"$set":[...]}  {"$str16":[...]}  passed through
//!
//! Zig types a port function may take or return:
//!   bool, any integer, f32/f64, []const u8 (text), zart.Bytes, ?T,
//!   []const T (list), tuple structs (→ $tuple), plain structs (→ object),
//!   enums (→ tag name), void (→ null), std.json.Value (raw).
//! A type can define its own codec form with
//!   pub fn zartEncode(self: T, w: *std.Io.Writer) std.Io.Writer.Error!void
//!   pub fn zartDecode(arena: Allocator, v: zart.Value) zart.DecodeError!T
//! A first parameter of type std.mem.Allocator receives a per-call arena.
//! Return an error to raise in the caller: the error name is the exception
//! type (name your errors after the original's exceptions, e.g.
//! `error.ValueError`). Call `zart.message(...)` first to set its text.
//!
//! This file is copied into every port. It must stay self-contained.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
pub const Value = std.json.Value;

pub const abi_version: u32 = 1;

/// Byte string (Python `bytes`, JS `Uint8Array`).
pub const Bytes = struct { data: []const u8 };

/// The allocator behind `za_alloc`, `za_call` results and `za_free`.
pub const allocator: Allocator = if (builtin.cpu.arch.isWasm())
    std.heap.wasm_allocator
else
    std.heap.smp_allocator;

// ------------------------------------------------------------ messages

threadlocal var msg_buf: [1024]u8 = undefined;
threadlocal var msg_len: usize = 0;

/// Sets the message of the next error a port function returns.
pub fn message(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&msg_buf, fmt, args) catch msg_buf[0..];
    msg_len = s.len;
}

// ------------------------------------------------------------ encoding

pub const max_safe_int: i128 = 1 << 53;

/// Writes an f64 so that it parses back as a float: markers for NaN, ±Inf
/// and -0; otherwise the shortest round-trip form with a `.` or exponent.
pub fn writeFloat(w: *Writer, x: f64) Writer.Error!void {
    if (std.math.isNan(x)) return w.writeAll("{\"$nan\":1}");
    if (std.math.isInf(x)) return w.writeAll(if (x > 0) "{\"$inf\":1}" else "{\"$inf\":-1}");
    if (x == 0 and std.math.signbit(x)) return w.writeAll("{\"$negzero\":1}");
    const a = @abs(x);
    if (a != 0 and (a >= 1e16 or a < 1e-4)) return w.print("{e}", .{x});
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable;
    try w.writeAll(s);
    if (std.mem.indexOfAny(u8, s, ".e") == null) try w.writeAll(".0");
}

pub fn writeInt(w: *Writer, x: anytype) Writer.Error!void {
    const v: i128 = @intCast(x);
    if (v > max_safe_int or v < -max_safe_int) return w.print("{{\"$int\":\"{d}\"}}", .{v});
    try w.print("{d}", .{v});
}

pub fn writeString(w: *Writer, s: []const u8) Writer.Error!void {
    if (!std.unicode.utf8ValidateSlice(s)) return writeBytes(w, s);
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

pub fn writeBytes(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeAll("{\"$bytes\":\"");
    var buf: [3 * 256]u8 = undefined;
    var out: [4 * 256]u8 = undefined;
    var i: usize = 0;
    while (i < s.len) {
        const n = @min(buf.len, s.len - i);
        @memcpy(buf[0..n], s[i .. i + n]);
        try w.writeAll(std.base64.standard.Encoder.encode(&out, buf[0..n]));
        i += n;
    }
    try w.writeAll("\"}");
}

/// Writes a dynamic JSON value with the codec rules (floats, big integers).
pub fn writeValue(w: *Writer, v: Value) Writer.Error!void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try writeInt(w, i),
        .float => |f| try writeFloat(w, f),
        .number_string => |s| try w.print("{{\"$int\":\"{s}\"}}", .{s}),
        .string => |s| try writeString(w, s),
        .array => |a| {
            try w.writeByte('[');
            for (a.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeValue(w, item);
            }
            try w.writeByte(']');
        },
        .object => |o| {
            try w.writeByte('{');
            var it = o.iterator();
            var i: usize = 0;
            while (it.next()) |e| : (i += 1) {
                if (i > 0) try w.writeByte(',');
                try std.json.Stringify.encodeJsonString(e.key_ptr.*, .{}, w);
                try w.writeByte(':');
                try writeValue(w, e.value_ptr.*);
            }
            try w.writeByte('}');
        },
    }
}

/// Writes a typed Zig value with the codec rules.
pub fn encode(w: *Writer, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    if (T == Value) return writeValue(w, value);
    if (T == Bytes) return writeBytes(w, value.data);
    if (comptime hasHook(T, "zartEncode")) return value.zartEncode(w);
    switch (@typeInfo(T)) {
        .void, .null => try w.writeAll("null"),
        .bool => try w.writeAll(if (value) "true" else "false"),
        .int, .comptime_int => try writeInt(w, value),
        .float, .comptime_float => try writeFloat(w, @floatCast(value)),
        .optional => if (value) |v| try encode(w, v) else try w.writeAll("null"),
        .@"enum" => try std.json.Stringify.encodeJsonString(@tagName(value), .{}, w),
        .error_set => try std.json.Stringify.encodeJsonString(@errorName(value), .{}, w),
        .array => try encode(w, @as([]const std.meta.Elem(T), &value)),
        .pointer => |p| switch (p.size) {
            .slice => if (p.child == u8) try writeString(w, value) else {
                try w.writeByte('[');
                for (value, 0..) |item, i| {
                    if (i > 0) try w.writeByte(',');
                    try encode(w, item);
                }
                try w.writeByte(']');
            },
            .one => switch (@typeInfo(p.child)) {
                .array => |arr| if (arr.child == u8) try writeString(w, value) else try encode(w, @as([]const arr.child, value)),
                else => try encode(w, value.*),
            },
            else => @compileError("zart: cannot encode pointer type " ++ @typeName(T)),
        },
        .@"struct" => |s| {
            if (s.is_tuple) {
                try w.writeAll("{\"$tuple\":[");
                inline for (s.field_names, 0..) |name, i| {
                    if (i > 0) try w.writeByte(',');
                    try encode(w, @field(value, name));
                }
                try w.writeAll("]}");
            } else {
                try w.writeByte('{');
                inline for (s.field_names, 0..) |name, i| {
                    if (i > 0) try w.writeByte(',');
                    try std.json.Stringify.encodeJsonString(name, .{}, w);
                    try w.writeByte(':');
                    try encode(w, @field(value, name));
                }
                try w.writeByte('}');
            }
        },
        else => @compileError("zart: cannot encode type " ++ @typeName(T)),
    }
}

// ------------------------------------------------------------ decoding

pub const DecodeError = error{ TypeError, OutOfMemory };

/// Returns the value of a single-key marker object such as {"$nan":1}.
pub fn marker(v: Value, key: []const u8) ?Value {
    if (v != .object or v.object.count() != 1) return null;
    return v.object.get(key);
}

/// True when T is a container type that declares `name`.
fn hasHook(comptime T: type, comptime name: []const u8) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, name),
        else => false,
    };
}

pub fn decode(comptime T: type, arena: Allocator, v: Value) DecodeError!T {
    if (T == Value) return v;
    if (comptime hasHook(T, "zartDecode")) return T.zartDecode(arena, v);
    if (T == Bytes) {
        const b = marker(v, "$bytes") orelse return error.TypeError;
        if (b != .string) return error.TypeError;
        const dec = std.base64.standard.Decoder;
        const n = dec.calcSizeForSlice(b.string) catch return error.TypeError;
        const buf = try arena.alloc(u8, n);
        dec.decode(buf, b.string) catch return error.TypeError;
        return .{ .data = buf };
    }
    switch (@typeInfo(T)) {
        .void => return if (v == .null) {} else error.TypeError,
        .bool => return if (v == .bool) v.bool else error.TypeError,
        .int => switch (v) {
            .integer => |i| return std.math.cast(T, i) orelse error.TypeError,
            .number_string => |s| return std.fmt.parseInt(T, s, 10) catch error.TypeError,
            .object => {
                const s = marker(v, "$int") orelse return error.TypeError;
                if (s != .string) return error.TypeError;
                return std.fmt.parseInt(T, s.string, 10) catch error.TypeError;
            },
            else => return error.TypeError,
        },
        .float => switch (v) {
            .float => |f| return @floatCast(f),
            .integer => |i| return @floatFromInt(i),
            .object => {
                if (marker(v, "$nan") != null) return std.math.nan(T);
                if (marker(v, "$negzero") != null) return -@as(T, 0.0);
                if (marker(v, "$inf")) |s| {
                    const neg = s == .integer and s.integer < 0;
                    return if (neg) -std.math.inf(T) else std.math.inf(T);
                }
                if (marker(v, "$int")) |s| if (s == .string) {
                    return std.fmt.parseFloat(T, s.string) catch error.TypeError;
                };
                return error.TypeError;
            },
            else => return error.TypeError,
        },
        .optional => |o| return if (v == .null) null else try decode(o.child, arena, v),
        .@"enum" => {
            if (v != .string) return error.TypeError;
            return std.meta.stringToEnum(T, v.string) orelse error.TypeError;
        },
        .pointer => |p| {
            if (p.size != .slice) @compileError("zart: cannot decode pointer type " ++ @typeName(T));
            if (p.child == u8) return if (v == .string) v.string else error.TypeError;
            const items = listItems(v) orelse return error.TypeError;
            const out = try arena.alloc(p.child, items.len);
            for (items, 0..) |item, i| out[i] = try decode(p.child, arena, item);
            return out;
        },
        .@"struct" => |s| {
            var out: T = undefined;
            if (s.is_tuple) {
                const items = listItems(v) orelse return error.TypeError;
                if (items.len != s.field_names.len) return error.TypeError;
                inline for (s.field_names, s.field_types, 0..) |name, ft, i| @field(out, name) = try decode(ft, arena, items[i]);
                return out;
            }
            if (v != .object) return error.TypeError;
            inline for (s.field_names, s.field_types, s.field_attrs) |name, ft, attrs| {
                if (v.object.get(name)) |fv| {
                    @field(out, name) = try decode(ft, arena, fv);
                } else if (attrs.defaultValue(ft)) |d| {
                    @field(out, name) = d;
                } else return error.TypeError;
            }
            return out;
        },
        else => @compileError("zart: cannot decode type " ++ @typeName(T)),
    }
}

/// Items of a JSON array or of a {"$tuple":[...]} marker.
fn listItems(v: Value) ?[]const Value {
    if (v == .array) return v.array.items;
    if (marker(v, "$tuple")) |t| if (t == .array) return t.array.items;
    return null;
}

// ------------------------------------------------------------ dispatch

fn writeErr(w: *Writer, typ: []const u8, msg: []const u8) Writer.Error!void {
    try w.writeAll("{\"err\":{\"type\":");
    try std.json.Stringify.encodeJsonString(typ, .{}, w);
    try w.writeAll(",\"message\":");
    try writeString(w, msg);
    try w.writeAll("}}");
}

fn invoke(comptime f: anytype, arena: Allocator, args: []const Value, w: *Writer) !void {
    const F = @TypeOf(f);
    const info = @typeInfo(F).@"fn";
    const takes_alloc = info.param_types.len > 0 and info.param_types[0].? == Allocator;
    const first = if (takes_alloc) 1 else 0;
    const want = info.param_types.len - first;
    if (args.len != want) {
        var buf: [96]u8 = undefined;
        return writeErr(w, "TypeError", std.fmt.bufPrint(&buf, "expected {d} arguments, got {d}", .{ want, args.len }) catch "wrong number of arguments");
    }
    var call_args: std.meta.ArgsTuple(F) = undefined;
    inline for (info.param_types, 0..) |p, i| {
        if (takes_alloc and i == 0) {
            call_args[0] = arena;
        } else {
            call_args[i] = decode(p.?, arena, args[i - first]) catch |e| switch (e) {
                error.TypeError => {
                    var buf: [160]u8 = undefined;
                    return writeErr(w, "TypeError", std.fmt.bufPrint(&buf, "argument {d}: expected {s}", .{ i - first + 1, @typeName(p.?) }) catch "bad argument");
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
    }
    msg_len = 0;
    const R = info.return_type.?;
    if (@typeInfo(R) == .error_union) {
        const result = @call(.auto, f, call_args) catch |err| return writeErr(w, @errorName(err), msg_buf[0..msg_len]);
        try w.writeAll("{\"ok\":");
        try encode(w, result);
        try w.writeByte('}');
    } else {
        const result = @call(.auto, f, call_args);
        try w.writeAll("{\"ok\":");
        try encode(w, result);
        try w.writeByte('}');
    }
}

/// Dispatcher over the listed public functions of `Port`.
pub fn Dispatch(comptime Port: type, comptime names: []const []const u8) type {
    return struct {
        pub const functions = names;

        /// Runs one call. The result is owned by `gpa`.
        pub fn call(gpa: Allocator, name: []const u8, input: []const u8) Allocator.Error![]u8 {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            var out: Writer.Allocating = .init(gpa);
            errdefer out.deinit();
            callInner(arena_state.allocator(), name, input, &out.writer) catch return error.OutOfMemory;
            return out.toOwnedSlice();
        }

        fn callInner(arena: Allocator, name: []const u8, input: []const u8, w: *Writer) !void {
            const args = std.json.parseFromSliceLeaky(Value, arena, input, .{}) catch
                return writeErr(w, "ZartProtocolError", "arguments are not valid JSON");
            if (args != .array) return writeErr(w, "ZartProtocolError", "arguments must be a JSON array");
            inline for (names) |n| {
                if (std.mem.eql(u8, n, name)) return invoke(@field(Port, n), arena, args.array.items, w);
            }
            return writeErr(w, "ZartUnknownFunction", name);
        }
    };
}

/// Exports the C ABI for a dispatcher. Call from a `comptime` block.
pub fn exportAbi(comptime D: type) void {
    const S = struct {
        fn call(np: [*]const u8, nl: usize, ip: [*]const u8, il: usize, out_len: *usize) callconv(.c) ?[*]u8 {
            const out = D.call(allocator, np[0..nl], ip[0..il]) catch return null;
            out_len.* = out.len;
            return out.ptr;
        }
        fn free(p: [*]u8, len: usize) callconv(.c) void {
            allocator.free(p[0..len]);
        }
        fn alloc(len: usize) callconv(.c) ?[*]u8 {
            const s = allocator.alloc(u8, len) catch return null;
            return s.ptr;
        }
        fn version() callconv(.c) u32 {
            return abi_version;
        }
    };
    @export(&S.call, .{ .name = "za_call" });
    @export(&S.free, .{ .name = "za_free" });
    @export(&S.alloc, .{ .name = "za_alloc" });
    @export(&S.version, .{ .name = "za_abi_version" });
}

// ------------------------------------------------------------ tests

const TestPort = struct {
    pub fn add(a: i64, b: i64) i64 {
        return a + b;
    }
    pub fn hsv(r: f64, g: f64, b: f64) struct { f64, f64, f64 } {
        return .{ r, g, b };
    }
    pub fn div(a: f64, b: f64) !f64 {
        if (b == 0) {
            message("float division by zero", .{});
            return error.ZeroDivisionError;
        }
        return a / b;
    }
    pub fn upper(gpa: Allocator, s: []const u8) ![]const u8 {
        return std.ascii.allocUpperString(gpa, s);
    }
    pub fn maybe(x: ?i64) ?i64 {
        return if (x) |v| v * 2 else null;
    }
    pub fn sum(xs: []const f64) f64 {
        var t: f64 = 0;
        for (xs) |x| t += x;
        return t;
    }
    pub fn big() i128 {
        return 1 << 60;
    }
};

const TD = Dispatch(TestPort, &.{ "add", "hsv", "div", "upper", "maybe", "sum", "big" });

fn expectCall(name: []const u8, args: []const u8, want: []const u8) !void {
    const got = try TD.call(std.testing.allocator, name, args);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "dispatch and codec" {
    try expectCall("add", "[2,3]", "{\"ok\":5}");
    try expectCall("hsv", "[0.5,1,{\"$negzero\":1}]", "{\"ok\":{\"$tuple\":[0.5,1.0,{\"$negzero\":1}]}}");
    try expectCall("div", "[1,0]", "{\"err\":{\"type\":\"ZeroDivisionError\",\"message\":\"float division by zero\"}}");
    try expectCall("div", "[{\"$inf\":1},2]", "{\"ok\":{\"$inf\":1}}");
    try expectCall("upper", "[\"abc\"]", "{\"ok\":\"ABC\"}");
    try expectCall("maybe", "[null]", "{\"ok\":null}");
    try expectCall("maybe", "[4]", "{\"ok\":8}");
    try expectCall("sum", "[[1,2.5]]", "{\"ok\":3.5}");
    try expectCall("big", "[]", "{\"ok\":{\"$int\":\"1152921504606846976\"}}");
    try expectCall("add", "[1]", "{\"err\":{\"type\":\"TypeError\",\"message\":\"expected 2 arguments, got 1\"}}");
    try expectCall("add", "[1,\"x\"]", "{\"err\":{\"type\":\"TypeError\",\"message\":\"argument 2: expected i64\"}}");
    try expectCall("nope", "[]", "{\"err\":{\"type\":\"ZartUnknownFunction\",\"message\":\"nope\"}}");
    try expectCall("add", "{", "{\"err\":{\"type\":\"ZartProtocolError\",\"message\":\"arguments are not valid JSON\"}}");
}

test "float formatting round-trips as float" {
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    for ([_]f64{ 1.0, 0.1, 1e300, 1e-300, -2.5, 1e16, 0.0 }) |x| {
        try writeFloat(&aw.writer, x);
        try aw.writer.writeByte(' ');
    }
    try std.testing.expectEqualStrings("1.0 0.1 1e300 1e-300 -2.5 1e16 0.0 ", aw.written());
}

test "bytes round trip" {
    var aw: Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try encode(&aw.writer, Bytes{ .data = "\x00\xffhi" });
    try std.testing.expectEqualStrings("{\"$bytes\":\"AP9oaQ==\"}", aw.written());
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(Value, arena.allocator(), aw.written(), .{});
    const b = try decode(Bytes, arena.allocator(), v);
    try std.testing.expectEqualStrings("\x00\xffhi", b.data);
}
