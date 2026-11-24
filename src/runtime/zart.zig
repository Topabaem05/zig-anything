//! zart: the zig-anything runtime that every Zig port links.
//!
//! A port is a plain Zig file (`port.zig`) with `pub fn`s. The generated
//! `bridge.zig` turns them into one C ABI entry point:
//!
//!   za_call(name, name_len, args_json, args_len, *out_len) -> result_json
//!   za_free(ptr, len)        za_alloc(len) -> ptr        za_abi_version() -> u32
//!   za_call_into(name, name_len, args_json, args_len, out, out_cap, *out_len) -> i32
//!   za_fetch(out, out_cap) -> len
//!   za_call_id(fn_index, args_json, args_len, out, out_cap) -> i32 (tagged result)
//!   za_fetch_tagged(out, out_cap)   za_fn_count()   za_fn_name(i, out, cap)
//!   za_packed_params(fn_index) -> u32   arguments that take $f64/$i64
//!   za_packed_scalars(fn_index) -> u32  number arguments (packed batch items)
//!   za_batch_new / _len / _run / _fetch / _free, za_batch_packed(h)
//!   za_stats(*Stats)   za_stats_reset()      memory counters (bench, tune)
//! za_call_into and za_call_id write into a buffer the caller keeps and
//! reuses (no allocation and no za_free per call). za_call_id also skips the
//! name lookup and takes only 32-bit integers, so FFI callers need no
//! argument conversions; generated wrappers use it after checking the
//! function order with za_fn_name.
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
//!   {"$f64":[off,n]}  {"$i64":[off,n]}   packed list arguments: n
//!       little-endian 8-byte values at byte `off` of the binary tail that
//!       follows the JSON after a NUL byte (args_json = JSON \0 tail). Only
//!       numeric slice parameters accept them: za_packed_params(fn_index)
//!       lists those (bit i: argument i)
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
pub const allocator: Allocator = .{ .ptr = undefined, .vtable = &counting_vtable };

/// Which allocator backs the port. The generated bridge.zig declares
/// `pub const zart_allocator: zart.AllocatorKind = .smp;` (unit.json
/// "allocator"); `c` needs libc, which the generated build.zig links.
pub const AllocatorKind = enum { smp, c, page };

const root = @import("root");
const allocator_kind: AllocatorKind = if (@hasDecl(root, "zart_allocator")) root.zart_allocator else .smp;

const backing: Allocator = if (builtin.cpu.arch.isWasm())
    std.heap.wasm_allocator
else switch (allocator_kind) {
    .smp => std.heap.smp_allocator,
    .c => std.heap.c_allocator,
    .page => std.heap.page_allocator,
};

/// Memory counters of the backing allocator (za_stats). The arena keeps
/// memory between calls, so `allocs` per call goes to zero once warm.
pub const Stats = extern struct {
    calls: u64 = 0,
    allocs: u64 = 0,
    bytes: u64 = 0,
    live: u64 = 0,
    peak: u64 = 0,
};

var stats: Stats = .{};

/// 64-bit atomics need a 64-bit target. wasm32 is single-threaded, and on
/// other 32-bit targets the counters are approximate under threads.
const atomic_stats = @sizeOf(usize) >= 8;

fn statAdd(p: *u64, v: u64) u64 {
    if (atomic_stats) return @atomicRmw(u64, p, .Add, v, .monotonic);
    const old = p.*;
    p.* = old +% v;
    return old;
}

fn statSub(p: *u64, v: u64) void {
    if (atomic_stats) {
        _ = @atomicRmw(u64, p, .Sub, v, .monotonic);
    } else p.* -%= v;
}

fn statMax(p: *u64, v: u64) void {
    if (atomic_stats) {
        _ = @atomicRmw(u64, p, .Max, v, .monotonic);
    } else p.* = @max(p.*, v);
}

fn statLoad(p: *const u64) u64 {
    return if (atomic_stats) @atomicLoad(u64, p, .monotonic) else p.*;
}

fn statStore(p: *u64, v: u64) void {
    if (atomic_stats) @atomicStore(u64, p, v, .monotonic) else p.* = v;
}

fn noteAlloc(len: usize) void {
    _ = statAdd(&stats.allocs, 1);
    _ = statAdd(&stats.bytes, len);
    statMax(&stats.peak, statAdd(&stats.live, len) + len);
}

fn noteFree(len: usize) void {
    statSub(&stats.live, len);
}

const counting_vtable: Allocator.VTable = .{
    .alloc = countAlloc,
    .resize = countResize,
    .remap = countRemap,
    .free = countFree,
};

fn countAlloc(_: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
    const p = backing.rawAlloc(len, a, ra) orelse return null;
    noteAlloc(len);
    return p;
}

fn countResize(_: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
    if (!backing.rawResize(mem, a, new_len, ra)) return false;
    if (new_len > mem.len) noteAlloc(new_len - mem.len) else noteFree(mem.len - new_len);
    return true;
}

fn countRemap(_: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
    const p = backing.rawRemap(mem, a, new_len, ra) orelse return null;
    if (new_len > mem.len) noteAlloc(new_len - mem.len) else noteFree(mem.len - new_len);
    return p;
}

fn countFree(_: *anyopaque, mem: []u8, a: std.mem.Alignment, ra: usize) void {
    backing.rawFree(mem, a, ra);
    noteFree(mem.len);
}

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
            if (comptime isNumber(p.child)) {
                if (marker(v, "$f64")) |b| return decodePacked(p.child, f64, arena, b);
                if (marker(v, "$i64")) |b| return decodePacked(p.child, i64, arena, b);
            }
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

fn isNumber(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .float => true,
        else => false,
    };
}

/// True when an argument of type T accepts a packed $f64/$i64 list.
fn takesPacked(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |o| takesPacked(o.child),
        .pointer => |p| p.size == .slice and p.child != u8 and isNumber(p.child) and !hasHook(T, "zartDecode"),
        else => false,
    };
}

fn isScalar(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |o| isScalar(o.child),
        .int, .float => true,
        else => false,
    };
}

/// Bit i is set when argument i of `f` (after an Allocator) passes `pred`.
fn argMask(comptime f: anytype, comptime pred: fn (type) bool) u32 {
    const info = @typeInfo(@TypeOf(f)).@"fn";
    const first = if (info.param_types.len > 0 and info.param_types[0].? == Allocator) 1 else 0;
    var mask: u32 = 0;
    for (info.param_types[first..], 0..) |p, i| {
        if (i < 32 and pred(p.?)) mask |= @as(u32, 1) << @intCast(i);
    }
    return mask;
}

/// Binary tail of the current call's arguments (after the NUL byte).
threadlocal var packed_tail: []const u8 = &.{};

/// Decodes a packed list ([off, n] into the binary tail, little-endian Elem
/// values) into []Child with the same conversions as the JSON path: floats
/// into int slices and out-of-range integers are TypeErrors, ints into
/// floats round to nearest.
fn decodePacked(comptime Child: type, comptime Elem: type, arena: Allocator, r: Value) DecodeError![]Child {
    if (r != .array or r.array.items.len != 2) return error.TypeError;
    const off_v = r.array.items[0];
    const n_v = r.array.items[1];
    if (off_v != .integer or n_v != .integer) return error.TypeError;
    const off = std.math.cast(usize, off_v.integer) orelse return error.TypeError;
    const count = std.math.cast(usize, n_v.integer) orelse return error.TypeError;
    const len = std.math.mul(usize, count, 8) catch return error.TypeError;
    if (off > packed_tail.len or len > packed_tail.len - off) return error.TypeError;
    const raw = packed_tail[off..][0..len];
    const out = try arena.alloc(Child, count);
    if (Child == Elem and builtin.cpu.arch.endian() == .little) {
        @memcpy(std.mem.sliceAsBytes(out), raw);
        return out;
    }
    if (@typeInfo(Child) == .int and Elem == f64) return error.TypeError;
    for (out, 0..) |*o, i| {
        const x: Elem = @bitCast(std.mem.readInt(u64, raw[i * 8 ..][0..8], .little));
        o.* = switch (@typeInfo(Child)) {
            .float => if (Elem == f64) @floatCast(x) else @floatFromInt(x),
            .int => std.math.cast(Child, x) orelse return error.TypeError,
            else => comptime unreachable,
        };
    }
    return out;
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

/// Number type a packed result of `f` takes (i64 or f64), or null when its
/// result is written as JSON only. f32 widens exactly as writeFloat does.
fn PackedRet(comptime f: anytype) ?type {
    const R = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    const P = if (@typeInfo(R) == .error_union) @typeInfo(R).error_union.payload else R;
    return switch (@typeInfo(P)) {
        .int => |i| if ((i.signedness == .signed and i.bits <= 64) or (i.signedness == .unsigned and i.bits <= 63)) i64 else null,
        .float => |fl| if (fl.bits <= 64) f64 else null,
        else => null,
    };
}

/// Calls `f` on decoded `args`. Writes `{"ok":...}` or `{"err":...}` to `w`
/// and returns false, except when `bits` is set and `f` has a PackedRet:
/// then a success stores the result's bits there and returns true.
fn invoke(comptime f: anytype, arena: Allocator, args: []const Value, w: *Writer, bits: ?*u64) !bool {
    const F = @TypeOf(f);
    const info = @typeInfo(F).@"fn";
    const takes_alloc = info.param_types.len > 0 and info.param_types[0].? == Allocator;
    const first = if (takes_alloc) 1 else 0;
    const want = info.param_types.len - first;
    if (args.len != want) {
        var buf: [96]u8 = undefined;
        try writeErr(w, "TypeError", std.fmt.bufPrint(&buf, "expected {d} arguments, got {d}", .{ want, args.len }) catch "wrong number of arguments");
        return false;
    }
    var call_args: std.meta.ArgsTuple(F) = undefined;
    inline for (info.param_types, 0..) |p, i| {
        if (takes_alloc and i == 0) {
            call_args[0] = arena;
        } else {
            call_args[i] = decode(p.?, arena, args[i - first]) catch |e| switch (e) {
                error.TypeError => {
                    var buf: [160]u8 = undefined;
                    try writeErr(w, "TypeError", std.fmt.bufPrint(&buf, "argument {d}: expected {s}", .{ i - first + 1, @typeName(p.?) }) catch "bad argument");
                    return false;
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
    }
    msg_len = 0;
    const R = info.return_type.?;
    const result = if (@typeInfo(R) == .error_union)
        @call(.auto, f, call_args) catch |err| {
            try writeErr(w, @errorName(err), msg_buf[0..msg_len]);
            return false;
        }
    else
        @call(.auto, f, call_args);
    if (comptime PackedRet(f)) |N| if (bits) |b| {
        b.* = if (N == i64) @bitCast(@as(i64, @intCast(result))) else @bitCast(@as(f64, @floatCast(result)));
        return true;
    };
    try w.writeAll("{\"ok\":");
    try encode(w, result);
    try w.writeByte('}');
    return false;
}

/// Splits `{"ok":V}` / `{"err":E}` into a tag byte and V / E.
fn tagged(res: []const u8) struct { tag: u8, body: []const u8 } {
    if (std.mem.startsWith(u8, res, "{\"ok\":")) return .{ .tag = 'o', .body = res[6 .. res.len - 1] };
    if (std.mem.startsWith(u8, res, "{\"err\":")) return .{ .tag = 'e', .body = res[7 .. res.len - 1] };
    return .{ .tag = 'e', .body = "{\"type\":\"ZartProtocolError\",\"message\":\"bad result\"}" };
}

/// Per-thread memory for calls: one arena (reset at the start of each
/// call, keeping up to `scratch_retain` bytes) and the last result.
const Scratch = struct {
    arena: std.heap.ArenaAllocator,
    last: []const u8 = &.{},
};

const scratch_retain = 1 << 20;

threadlocal var scratch: ?Scratch = null;

fn scratchState() *Scratch {
    if (scratch == null) scratch = .{ .arena = .init(allocator) };
    return &scratch.?;
}

/// Dispatcher over the listed public functions of `Port`.
pub fn Dispatch(comptime Port: type, comptime names: []const []const u8) type {
    return struct {
        pub const functions = names;
        pub const packed_masks: [names.len]u32 = blk: {
            var m: [names.len]u32 = undefined;
            for (names, 0..) |n, i| m[i] = argMask(@field(Port, n), takesPacked);
            break :blk m;
        };
        /// Bit i: argument i is a number (or an optional one), so batch items
        /// for it may arrive packed.
        pub const scalar_masks: [names.len]u32 = blk: {
            var m: [names.len]u32 = undefined;
            for (names, 0..) |n, i| m[i] = argMask(@field(Port, n), isScalar);
            break :blk m;
        };
        /// 'q' (i64) or 'd' (f64) when function i can return packed results, else 0.
        pub const packed_ret: [names.len]u8 = blk: {
            var m: [names.len]u8 = undefined;
            for (names, 0..) |n, i| m[i] = if (PackedRet(@field(Port, n))) |N| (if (N == i64) 'q' else 'd') else 0;
            break :blk m;
        };

        /// Runs function `id` on decoded arguments with this thread's scratch
        /// memory, as callScratch does with JSON text. Returns null when
        /// `bits` received a packed result (see invoke), else the result
        /// text, valid until the next call on this thread. The caller counts
        /// the call in stats.calls (batches add theirs once per chunk: one
        /// shared atomic per call stops threads from scaling).
        pub fn callValues(id: u32, args: []const Value, bits: ?*u64) Allocator.Error!?[]const u8 {
            const s = scratchState();
            _ = s.arena.reset(.{ .retain_with_limit = scratch_retain });
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            const arena = s.arena.allocator();
            var out: Writer.Allocating = .init(arena);
            inline for (names, 0..) |n, k| {
                if (k == id) {
                    const stored = invoke(@field(Port, n), arena, args, &out.writer, bits) catch return error.OutOfMemory;
                    if (stored) return null;
                    s.last = out.written();
                    return s.last;
                }
            }
            return "{\"err\":{\"type\":\"ZartUnknownFunction\",\"message\":\"bad function index\"}}";
        }

        /// Runs one call. The result is owned by `gpa`.
        pub fn call(gpa: Allocator, name: []const u8, input: []const u8) Allocator.Error![]u8 {
            return gpa.dupe(u8, try callScratch(name, input));
        }

        /// Runs one call with this thread's scratch memory. The result stays
        /// valid until the next call on the same thread.
        pub fn callScratch(name: []const u8, input: []const u8) Allocator.Error![]const u8 {
            const s = scratchState();
            _ = statAdd(&stats.calls, 1);
            _ = s.arena.reset(.{ .retain_with_limit = scratch_retain });
            // A pinned run starts every call from the same random state, as
            // the drivers do for the original (random.seed(0) per call).
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            const arena = s.arena.allocator();
            var out: Writer.Allocating = .init(arena);
            callInner(arena, name, input, &out.writer) catch return error.OutOfMemory;
            s.last = out.written();
            return s.last;
        }

        fn callInner(arena: Allocator, name: []const u8, input: []const u8, w: *Writer) !void {
            // JSON text never holds a raw NUL: one starts the packed tail.
            const nul = std.mem.indexOfScalar(u8, input, 0);
            packed_tail = if (nul) |i| input[i + 1 ..] else &.{};
            defer packed_tail = &.{};
            const json = if (nul) |i| input[0..i] else input;
            const args = std.json.parseFromSliceLeaky(Value, arena, json, .{}) catch
                return writeErr(w, "ZartProtocolError", "arguments are not valid JSON");
            if (args != .array) return writeErr(w, "ZartProtocolError", "arguments must be a JSON array");
            inline for (names) |n| {
                if (std.mem.eql(u8, n, name)) {
                    _ = try invoke(@field(Port, n), arena, args.array.items, w, null);
                    return;
                }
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
        /// Writes the result into the caller's buffer. Returns 0 when it fit,
        /// 1 when `out_cap` is too small (then *out_len is the size needed and
        /// za_fetch copies the result without running the call again), and
        /// -1 when memory ran out.
        fn callInto(np: [*]const u8, nl: usize, ip: [*]const u8, il: usize, out: [*]u8, out_cap: usize, out_len: *usize) callconv(.c) i32 {
            const res = D.callScratch(np[0..nl], ip[0..il]) catch return -1;
            out_len.* = res.len;
            if (res.len > out_cap) return 1;
            @memcpy(out[0..res.len], res);
            return 0;
        }
        /// Fast entry point: function by index (unit.json order), 32-bit
        /// sizes (no conversions needed by FFI callers), and a tagged result:
        /// 'o' + value JSON, or 'e' + {"type","message"} JSON. Returns the
        /// length written, -(length needed) when `cap` is too small (then
        /// za_fetch_tagged copies it), or minInt(i32) when memory ran out.
        fn callId(id: u32, ip: [*]const u8, il: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
            if (id >= D.functions.len) return std.math.minInt(i32);
            const res = D.callScratch(D.functions[id], ip[0..il]) catch return std.math.minInt(i32);
            const t = tagged(res);
            const need = t.body.len + 1;
            if (need > std.math.maxInt(i32)) return std.math.minInt(i32);
            if (need > cap) return -@as(i32, @intCast(need));
            out[0] = t.tag;
            @memcpy(out[1..need], t.body);
            return @intCast(need);
        }
        fn fetchTagged(out: [*]u8, cap: u32) callconv(.c) u32 {
            const t = tagged(scratchState().last);
            const need = t.body.len + 1;
            if (cap < need) return 0;
            out[0] = t.tag;
            @memcpy(out[1..need], t.body);
            return @intCast(need);
        }
        fn readStats(out: *Stats) callconv(.c) void {
            out.* = .{
                .calls = statLoad(&stats.calls),
                .allocs = statLoad(&stats.allocs),
                .bytes = statLoad(&stats.bytes),
                .live = statLoad(&stats.live),
                .peak = statLoad(&stats.peak),
            };
        }
        /// Starts a new measurement: frees this thread's scratch memory (so
        /// the next calls start cold and their working set shows in `peak`),
        /// then counts from zero and sets peak to the live bytes. Do not call
        /// it while a za_call_into/za_fetch result is still needed.
        fn resetStats() callconv(.c) void {
            if (scratch) |*sc| {
                sc.arena.deinit();
                scratch = null;
            }
            statStore(&stats.calls, 0);
            statStore(&stats.allocs, 0);
            statStore(&stats.bytes, 0);
            statStore(&stats.peak, statLoad(&stats.live));
        }
        /// Arguments of function `id` that accept a packed $f64/$i64 list.
        fn packedParams(id: u32) callconv(.c) u32 {
            return if (id < D.packed_masks.len) D.packed_masks[id] else 0;
        }
        /// Arguments of function `id` that are numbers: batch items for them
        /// may arrive packed (za_batch_new).
        fn packedScalars(id: u32) callconv(.c) u32 {
            return if (id < D.scalar_masks.len) D.scalar_masks[id] else 0;
        }
        fn fnCount() callconv(.c) u32 {
            return D.functions.len;
        }
        /// Name of function `i`; returns its length, or -1.
        fn fnName(i: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
            if (i >= D.functions.len) return -1;
            const n = D.functions[i];
            if (n.len > cap) return -1;
            @memcpy(out[0..n.len], n);
            return @intCast(n.len);
        }
        /// Copies the last result of this thread (after za_call_into returned 1).
        fn fetch(out: [*]u8, out_cap: usize) callconv(.c) usize {
            const s = scratchState();
            const n = @min(out_cap, s.last.len);
            @memcpy(out[0..n], s.last[0..n]);
            return n;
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
    @export(&S.callInto, .{ .name = "za_call_into" });
    @export(&S.callId, .{ .name = "za_call_id" });
    @export(&S.fetchTagged, .{ .name = "za_fetch_tagged" });
    @export(&S.fnCount, .{ .name = "za_fn_count" });
    @export(&S.readStats, .{ .name = "za_stats" });
    @export(&S.resetStats, .{ .name = "za_stats_reset" });
    @export(&S.fnName, .{ .name = "za_fn_name" });
    @export(&S.packedParams, .{ .name = "za_packed_params" });
    @export(&S.packedScalars, .{ .name = "za_packed_scalars" });
    @export(&S.fetch, .{ .name = "za_fetch" });
    @export(&S.free, .{ .name = "za_free" });
    @export(&S.alloc, .{ .name = "za_alloc" });
    @export(&S.version, .{ .name = "za_abi_version" });
    @export(&pinExport, .{ .name = "za_pin" });
    exportBatch(D);
}

// ------------------------------------------------------------ clock and random

/// Pinned clock: 2023-11-14T22:13:20Z, the value the drivers give the
/// original during `record --pin-clock` and `diff`.
pub const pinned_seconds: f64 = 1_700_000_000.0;
pub const pinned_ms: i64 = 1_700_000_000_000;

var pinned_flag: std.atomic.Value(u32) = .init(0);

fn isPinned() bool {
    return pinned_flag.load(.monotonic) != 0;
}

/// za_pin(1) pins the clock and random numbers (drivers call it while
/// they check a unit recorded with --pin-clock); za_pin(0) unpins.
fn pinExport(on: u32) callconv(.c) void {
    pinned_flag.store(on, .monotonic);
}

/// Wall clock in seconds since 1970 (Python time.time()). Pinned: a fixed
/// value. On wasm there is no clock: pass the time in as an argument, or
/// use it pinned.
pub fn time() f64 {
    if (isPinned()) return pinned_seconds;
    return @as(f64, @floatFromInt(nowNs())) / 1e9;
}

/// Milliseconds since 1970 (JS Date.now()).
pub fn timeMs() i64 {
    if (isPinned()) return pinned_ms;
    return @intCast(@divFloor(nowNs(), std.time.ns_per_ms));
}

/// Nanoseconds since 1970 (Python time.time_ns()).
pub fn timeNs() i128 {
    if (isPinned()) return @as(i128, pinned_ms) * std.time.ns_per_ms;
    return nowNs();
}

fn nowNs() i128 {
    if (comptime builtin.cpu.arch.isWasm() or !builtin.link_libc) return 0;
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// MT19937 as CPython's `random` module uses it.
pub const Mt19937 = struct {
    mt: [624]u32,
    index: usize,

    fn initGenrand(s: u32) Mt19937 {
        var g: Mt19937 = .{ .mt = undefined, .index = 624 };
        g.mt[0] = s;
        var i: usize = 1;
        while (i < 624) : (i += 1) {
            const prev = g.mt[i - 1];
            g.mt[i] = 1812433253 *% (prev ^ (prev >> 30)) +% @as(u32, @intCast(i));
        }
        return g;
    }

    /// `random.seed(n)` for a non-negative integer n below 2^64.
    pub fn pythonSeed(n: u64) Mt19937 {
        var key: [2]u32 = .{ @truncate(n), @truncate(n >> 32) };
        const key_len: usize = if (n >> 32 != 0) 2 else 1;
        var g = initGenrand(19650218);
        var i: usize = 1;
        var j: usize = 0;
        var k: usize = @max(624, key_len);
        while (k > 0) : (k -= 1) {
            const prev = g.mt[i - 1];
            g.mt[i] = (g.mt[i] ^ ((prev ^ (prev >> 30)) *% 1664525)) +% key[j] +% @as(u32, @intCast(j));
            i += 1;
            j += 1;
            if (i >= 624) {
                g.mt[0] = g.mt[623];
                i = 1;
            }
            if (j >= key_len) j = 0;
        }
        k = 623;
        while (k > 0) : (k -= 1) {
            const prev = g.mt[i - 1];
            g.mt[i] = (g.mt[i] ^ ((prev ^ (prev >> 30)) *% 1566083941)) -% @as(u32, @intCast(i));
            i += 1;
            if (i >= 624) {
                g.mt[0] = g.mt[623];
                i = 1;
            }
        }
        g.mt[0] = 0x80000000;
        key = undefined;
        return g;
    }

    pub fn pythonSeed0() Mt19937 {
        return pythonSeed(0);
    }

    pub fn next(g: *Mt19937) u32 {
        if (g.index >= 624) {
            var kk: usize = 0;
            while (kk < 624) : (kk += 1) {
                const y = (g.mt[kk] & 0x80000000) | (g.mt[(kk + 1) % 624] & 0x7fffffff);
                g.mt[kk] = g.mt[(kk + 397) % 624] ^ (y >> 1) ^ (if (y & 1 != 0) @as(u32, 0x9908b0df) else 0);
            }
            g.index = 0;
        }
        var y = g.mt[g.index];
        g.index += 1;
        y ^= y >> 11;
        y ^= (y << 7) & 0x9d2c5680;
        y ^= (y << 15) & 0xefc60000;
        y ^= y >> 18;
        return y;
    }

    /// `random.random()`: 53 random bits in [0, 1).
    pub fn float(g: *Mt19937) f64 {
        const a: f64 = @floatFromInt(g.next() >> 5);
        const b: f64 = @floatFromInt(g.next() >> 6);
        return (a * 67108864.0 + b) * (1.0 / 9007199254740992.0);
    }

    /// `random.getrandbits(k)` for 0 < k <= 64.
    pub fn bits(g: *Mt19937, k: u7) u64 {
        if (k <= 32) return g.next() >> @intCast(32 - @as(u6, @intCast(k)));
        const lo: u64 = g.next();
        const hi: u64 = g.next() >> @intCast(64 - @as(u7, k));
        return lo | (hi << 32);
    }

    /// `random._randbelow(n)` for 0 < n <= 2^63.
    pub fn below(g: *Mt19937, n: u64) u64 {
        const k: u7 = @intCast(64 - @clz(n));
        while (true) {
            const r = g.bits(k);
            if (r < n) return r;
        }
    }
};

threadlocal var pinned_rng: Mt19937 = undefined;
threadlocal var free_rng: ?std.Random.DefaultPrng = null;

/// `random.random()` (Python) / `Math.random()` (JS). Pinned: the CPython
/// sequence after `random.seed(0)`, restarted at every call.
pub fn random() f64 {
    if (isPinned()) return pinned_rng.float();
    return freeRng().float(f64);
}

/// `random.randint(a, b)`: a <= result <= b.
pub fn randint(a: i64, b: i64) i64 {
    if (b < a) return a;
    const width: u64 = @intCast(@as(i128, b) - a + 1);
    if (isPinned()) return a +% @as(i64, @bitCast(pinned_rng.below(width)));
    return a +% @as(i64, @bitCast(freeRng().uintLessThan(u64, width)));
}

fn freeRng() std.Random {
    if (free_rng == null) {
        var stack_byte: u8 = 0;
        free_rng = .init(@as(u64, @truncate(@as(u128, @bitCast(nowNs())))) ^ @intFromPtr(&stack_byte));
    }
    return free_rng.?.random();
}

// ------------------------------------------------------------ batches

/// Items of one batch: kept in Zig between runs so they cross the bridge
/// once, already parsed. Each run decodes them per call, as a loop would.
const BatchState = struct {
    fn_id: u32,
    param: u32,
    mem: std.heap.ArenaAllocator,
    items: Items,
    out: std.heap.ArenaAllocator,
    /// Results as raw numbers ('q'/'d' + 8 bytes each) when the caller asked
    /// for them (za_batch_packed) and the function returns a number.
    packed_results: bool = false,
    /// Tagged result of the last run ('o' + array, 'e' + error, or 'q'/'d').
    result: []const u8 = &.{},
};

/// Batch items: parsed JSON values, or packed numbers (8 bytes each, made
/// into a Value only when the item runs).
const Items = union(enum) {
    json: []const Value,
    ints: []const i64,
    floats: []const f64,

    fn len(self: Items) usize {
        return switch (self) {
            inline else => |x| x.len,
        };
    }

    fn get(self: Items, i: usize) Value {
        return switch (self) {
            .json => |x| x[i],
            .ints => |x| .{ .integer = x[i] },
            .floats => |x| .{ .float = x[i] },
        };
    }
};

const no_error = std.math.maxInt(usize);

const Chunk = struct {
    lo: usize,
    hi: usize,
    fn_id: u32,
    param: u32,
    items: Items,
    /// This chunk's copy of the arguments; the batched slot changes per item.
    args: []Value,
    results: [][]const u8,
    /// Packed results (bits per item), or null for JSON results.
    bits: ?[]u64,
    first_err: *usize,
    arena: std.heap.ArenaAllocator,
    err_index: usize = no_error,
    err_text: []const u8 = &.{},
    oom: bool = false,
};

fn runChunk(comptime D: type, c: *Chunk) void {
    const a = c.arena.allocator();
    var i = c.lo;
    var calls: u64 = 0;
    defer _ = statAdd(&stats.calls, calls);
    while (i < c.hi) : (i += 1) {
        // An earlier item already failed: the result is that error.
        if (i > @atomicLoad(usize, c.first_err, .monotonic)) break;
        c.args[c.param] = c.items.get(i);
        const slot = if (c.bits) |b| &b[i] else null;
        const out = D.callValues(c.fn_id, c.args, slot) catch return markOom(c);
        calls += 1;
        const res = out orelse continue;
        const t = tagged(res);
        if (t.tag == 'e') {
            c.err_index = i;
            c.err_text = a.dupe(u8, t.body) catch return markOom(c);
            _ = @atomicRmw(usize, c.first_err, .Min, i, .monotonic);
            return;
        }
        c.results[i] = a.dupe(u8, t.body) catch return markOom(c);
    }
}

fn markOom(c: *Chunk) void {
    c.oom = true;
    _ = @atomicRmw(usize, c.first_err, .Min, 0, .monotonic);
}

fn workerMain(comptime D: type, c: *Chunk) void {
    runChunk(D, c);
    // The thread ends here: free its scratch memory.
    if (scratch) |*sc| {
        sc.arena.deinit();
        scratch = null;
    }
}

const can_thread = !builtin.single_threaded and !builtin.cpu.arch.isWasm();

/// Monotonic nanoseconds, or 0 without a clock (then batches use the CPU count).
fn monoNs() u64 {
    if (comptime builtin.cpu.arch.isWasm() or !builtin.link_libc) return 0;
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Items a batch first runs on the calling thread to time the function.
const batch_probe = 512;
/// Work each extra thread must get to pay for starting it.
const ns_per_worker = 250 * std.time.ns_per_us;

/// Runs the function over every item with the other arguments in
/// `args_text` (a JSON array without the batched one), on up to `threads`
/// threads (0: one per CPU). Writes the tagged result to `st.result`.
fn runBatch(comptime D: type, st: *BatchState, args_text: []const u8, threads: u32) Allocator.Error!void {
    _ = st.out.reset(.{ .retain_with_limit = scratch_retain });
    const oa = st.out.allocator();
    const parsed = std.json.parseFromSliceLeaky(Value, oa, args_text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    const other = if (parsed) |v| (if (v == .array) v.array.items else null) else null;
    if (other == null) {
        st.result = "e{\"type\":\"ZartProtocolError\",\"message\":\"batch arguments must be a JSON array\"}";
        return;
    }
    if (st.param > other.?.len) {
        st.result = "e{\"type\":\"TypeError\",\"message\":\"batch: too few arguments for the batched position\"}";
        return;
    }

    const n = st.items.len();
    const results = try oa.alloc([]const u8, n);
    const tag: u8 = if (st.packed_results) D.packed_ret[st.fn_id] else 0;
    const bits: ?[]u64 = if (tag != 0) try oa.alloc(u64, n) else null;
    var first_err: usize = no_error;
    var want: usize = if (threads == 0) (if (can_thread) std.Thread.getCpuCount() catch 1 else 1) else threads;
    if (!can_thread) want = 1;
    // Chunk 0 runs first, on this thread. With threads == 0 it is a probe:
    // the rest goes to as many threads as its estimated time pays for.
    // Thread starts cost more than whole runs of a cheap function.
    const probe = if (threads == 0 and want > 1) @min(n, batch_probe) else 0;
    var workers = @max(1, @min(want, (n - probe) / 16));
    const chunks = try oa.alloc(Chunk, workers + 1);
    for (chunks) |*c| {
        const args = try oa.alloc(Value, other.?.len + 1);
        @memcpy(args[0..st.param], other.?[0..st.param]);
        @memcpy(args[st.param + 1 ..], other.?[st.param..]);
        c.* = .{
            .lo = 0,
            .hi = probe,
            .fn_id = st.fn_id,
            .param = st.param,
            .items = st.items,
            .args = args,
            .results = results,
            .bits = bits,
            .first_err = &first_err,
            .arena = .init(allocator),
        };
    }
    defer for (chunks) |*c| c.arena.deinit();
    if (probe > 0) {
        const t0 = monoNs();
        runChunk(D, &chunks[0]);
        const spent = monoNs() -| t0;
        if (t0 != 0 and n > probe) {
            const rest_ns = spent / probe * (n - probe) + spent % probe * (n - probe) / probe;
            workers = @max(1, @min(workers, rest_ns / ns_per_worker));
        }
    }
    const rest = chunks[1 .. workers + 1];
    for (rest, 0..) |*c, k| {
        c.lo = probe + (n - probe) * k / workers;
        c.hi = probe + (n - probe) * (k + 1) / workers;
    }
    if (comptime can_thread) {
        const handles = try oa.alloc(?std.Thread, workers);
        @memset(handles, null);
        for (rest[1..], 1..) |*c, k| {
            handles[k] = std.Thread.spawn(.{}, workerMain, .{ D, c }) catch null;
        }
        runChunk(D, &rest[0]);
        for (rest[1..], 1..) |*c, k| {
            if (handles[k]) |h| h.join() else runChunk(D, c);
        }
    } else {
        for (rest) |*c| runChunk(D, c);
    }

    if (first_err != no_error) {
        for (chunks) |c| if (c.oom) return error.OutOfMemory;
        for (chunks) |c| if (c.err_index == first_err) {
            // 'e' + {"index":i,"type":...,"message":...}
            const body = c.err_text;
            st.result = try std.fmt.allocPrint(oa, "e{{\"index\":{d},{s}", .{ first_err, if (body.len > 1) body[1..] else "}" });
            return;
        };
    }
    if (bits) |b| {
        const out = try oa.alloc(u8, 1 + 8 * n);
        out[0] = tag;
        for (b, 0..) |x, i| std.mem.writeInt(u64, out[1 + 8 * i ..][0..8], x, .little);
        st.result = out;
        return;
    }
    var total: usize = 3 + n;
    for (results) |r| total += r.len;
    var out: std.ArrayList(u8) = try .initCapacity(oa, total);
    out.appendSliceAssumeCapacity("o[");
    for (results, 0..) |r, i| {
        if (i > 0) out.appendAssumeCapacity(',');
        out.appendSliceAssumeCapacity(r);
    }
    out.appendAssumeCapacity(']');
    st.result = out.items;
}

/// Parses the items of za_batch_new: a JSON array, or (for a number
/// parameter, see scalar_masks) {"$i64"|"$f64":[0,n]} NUL + n packed values.
/// Returns null for bad input.
fn batchItems(comptime D: type, ma: Allocator, id: u32, param: u32, input: []const u8) Allocator.Error!?Items {
    if (std.mem.indexOfScalar(u8, input, 0)) |nul| {
        if (param >= 32 or D.scalar_masks[id] >> @intCast(param) & 1 == 0) return null;
        const head = std.json.parseFromSliceLeaky(Value, ma, input[0..nul], .{}) catch return null;
        const is_f = marker(head, "$f64") != null;
        const r = marker(head, "$f64") orelse marker(head, "$i64") orelse return null;
        if (r != .array or r.array.items.len != 2 or r.array.items[0] != .integer or r.array.items[1] != .integer) return null;
        const tail = input[nul + 1 ..];
        const count = std.math.cast(usize, r.array.items[1].integer) orelse return null;
        if (r.array.items[0].integer != 0 or count > tail.len / 8) return null;
        const raw = tail[0 .. count * 8];
        if (is_f) {
            const out = try ma.alloc(f64, count);
            for (out, 0..) |*o, i| o.* = @bitCast(std.mem.readInt(u64, raw[i * 8 ..][0..8], .little));
            return .{ .floats = out };
        }
        const out = try ma.alloc(i64, count);
        for (out, 0..) |*o, i| o.* = std.mem.readInt(i64, raw[i * 8 ..][0..8], .little);
        return .{ .ints = out };
    }
    const text = try ma.dupe(u8, input);
    const v = std.json.parseFromSliceLeaky(Value, ma, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (v == .array) .{ .json = v.array.items } else null;
}

fn exportBatch(comptime D: type) void {
    const B = struct {
        /// za_batch_new(fn index, batched parameter position, JSON array of
        /// items) -> handle, or 0 for a bad index or a bad array.
        fn new(id: u32, param: u32, ip: [*]const u8, il: u32) callconv(.c) usize {
            if (id >= D.functions.len) return 0;
            const st = allocator.create(BatchState) catch return 0;
            st.* = .{ .fn_id = id, .param = param, .mem = .init(allocator), .items = .{ .json = &.{} }, .out = .init(allocator) };
            st.items = (batchItems(D, st.mem.allocator(), id, param, ip[0..il]) catch return fail(st)) orelse return fail(st);
            return @intFromPtr(st);
        }
        fn fail(st: *BatchState) usize {
            st.mem.deinit();
            st.out.deinit();
            allocator.destroy(st);
            return 0;
        }
        /// Asks for packed results ('q' + i64s or 'd' + f64s, little-endian)
        /// from later runs. Returns the tag, or 0 when the function's result
        /// is not a number (results stay JSON).
        fn packedResults(h: usize) callconv(.c) u32 {
            if (h == 0) return 0;
            const st: *BatchState = @ptrFromInt(h);
            const tag = D.packed_ret[st.fn_id];
            st.packed_results = tag != 0;
            return tag;
        }
        fn len(h: usize) callconv(.c) u32 {
            if (h == 0) return 0;
            const st: *BatchState = @ptrFromInt(h);
            return @intCast(st.items.len());
        }
        /// Same return convention as za_call_id; the result is 'o' + JSON
        /// array of results, or 'e' + the first failing item's error with
        /// its "index". za_batch_fetch copies a result that did not fit.
        fn run(h: usize, ip: [*]const u8, il: u32, threads: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
            if (h == 0) return std.math.minInt(i32);
            const st: *BatchState = @ptrFromInt(h);
            runBatch(D, st, ip[0..il], threads) catch return std.math.minInt(i32);
            const need = st.result.len;
            if (need > std.math.maxInt(i32)) return std.math.minInt(i32);
            if (need > cap) return -@as(i32, @intCast(need));
            @memcpy(out[0..need], st.result);
            return @intCast(need);
        }
        fn fetch(h: usize, out: [*]u8, cap: u32) callconv(.c) u32 {
            if (h == 0) return 0;
            const st: *BatchState = @ptrFromInt(h);
            if (cap < st.result.len) return 0;
            @memcpy(out[0..st.result.len], st.result);
            return @intCast(st.result.len);
        }
        fn free(h: usize) callconv(.c) void {
            if (h == 0) return;
            _ = fail(@ptrFromInt(h));
        }
    };
    @export(&B.new, .{ .name = "za_batch_new" });
    @export(&B.len, .{ .name = "za_batch_len" });
    @export(&B.packedResults, .{ .name = "za_batch_packed" });
    @export(&B.run, .{ .name = "za_batch_run" });
    @export(&B.fetch, .{ .name = "za_batch_fetch" });
    @export(&B.free, .{ .name = "za_batch_free" });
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
    pub fn isum(gpa: Allocator, label: []const u8, xs: ?[]const i32) !i64 {
        _ = gpa;
        _ = label;
        var t: i64 = 0;
        for (xs orelse &.{}) |x| t += x;
        return t;
    }
};

const TD = Dispatch(TestPort, &.{ "add", "hsv", "div", "upper", "maybe", "sum", "big", "isum" });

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

test "packed list arguments" {
    // Tail: 1.0, 2.5 (f64) then 1, -2, 40 (i64).
    const f = [_]f64{ 1.0, 2.5 };
    const i = [_]i64{ 1, -2, 40 };
    const tail = comptime std.mem.toBytes(f) ++ std.mem.toBytes(i);
    try expectCall("sum", "[{\"$f64\":[0,2]}]\x00" ++ tail, "{\"ok\":3.5}");
    try expectCall("sum", "[{\"$i64\":[16,3]}]\x00" ++ tail, "{\"ok\":39.0}");
    try expectCall("isum", "[\"x\",{\"$i64\":[16,3]}]\x00" ++ tail, "{\"ok\":39}");
    try expectCall("isum", "[\"x\",{\"$i64\":[16,0]}]\x00" ++ tail, "{\"ok\":0}");
    // As in JSON: floats into an int slice and out-of-range ints are TypeErrors.
    const e2 = "{\"err\":{\"type\":\"TypeError\",\"message\":\"argument 2: expected ?[]const i32\"}}";
    try expectCall("isum", "[\"x\",{\"$f64\":[0,1]}]\x00" ++ tail, e2);
    const big = comptime std.mem.toBytes([_]i64{1 << 40});
    try expectCall("isum", "[\"x\",{\"$i64\":[0,1]}]\x00" ++ big, e2);
    // Ranges outside the tail, and a call without a tail.
    const e1 = "{\"err\":{\"type\":\"TypeError\",\"message\":\"argument 1: expected []const f64\"}}";
    try expectCall("sum", "[{\"$f64\":[8,5]}]\x00" ++ tail, e1);
    try expectCall("sum", "[{\"$f64\":[-1,1]}]\x00" ++ tail, e1);
    try expectCall("sum", "[{\"$f64\":[0,1]}]", e1);
    // The tail belongs to one call only.
    try expectCall("sum", "[[1,2]]", "{\"ok\":3.0}");
    // Only numeric slices take packed lists; the mask skips the Allocator.
    try std.testing.expectEqual(@as(u32, 0), TD.packed_masks[0]);
    try std.testing.expectEqual(@as(u32, 1), TD.packed_masks[5]);
    try std.testing.expectEqual(@as(u32, 0b10), TD.packed_masks[7]);
    try std.testing.expectEqual(@as(u32, 0), TD.packed_masks[3]);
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

test "scratch calls reuse memory and keep the last result" {
    const a = try TD.callScratch("add", "[2,3]");
    try std.testing.expectEqualStrings("{\"ok\":5}", a);
    const b = try TD.callScratch("upper", "[\"abc\"]");
    try std.testing.expectEqualStrings("{\"ok\":\"ABC\"}", b);
    try std.testing.expectEqualStrings(b, scratchState().last);
}

test "tagged results" {
    const ok = tagged("{\"ok\":{\"$tuple\":[1]}}");
    try std.testing.expectEqual(@as(u8, 'o'), ok.tag);
    try std.testing.expectEqualStrings("{\"$tuple\":[1]}", ok.body);
    const err = tagged("{\"err\":{\"type\":\"ValueError\",\"message\":\"\"}}");
    try std.testing.expectEqual(@as(u8, 'e'), err.tag);
    try std.testing.expectEqualStrings("{\"type\":\"ValueError\",\"message\":\"\"}", err.body);
}

test "the counting allocator tracks live and peak bytes" {
    const before = stats.live;
    const a = try allocator.alloc(u8, 1000);
    try std.testing.expect(stats.live == before + 1000);
    try std.testing.expect(stats.peak >= before + 1000);
    allocator.free(a);
    try std.testing.expectEqual(before, stats.live);
}

fn batchFor(id: u32, param: u32, items: []const u8) !*BatchState {
    const st = try allocator.create(BatchState);
    st.* = .{ .fn_id = id, .param = param, .mem = .init(allocator), .items = .{ .json = &.{} }, .out = .init(allocator) };
    st.items = (try batchItems(TD, st.mem.allocator(), id, param, items)).?;
    return st;
}

fn freeBatch(st: *BatchState) void {
    st.mem.deinit();
    st.out.deinit();
    allocator.destroy(st);
}

test "batch runs match single calls, on one thread and many" {
    // add(item, 10) over 100 items; the batched parameter is the first.
    var items: std.ArrayList(u8) = .empty;
    defer items.deinit(std.testing.allocator);
    try items.append(std.testing.allocator, '[');
    for (0..100) |i| {
        if (i > 0) try items.append(std.testing.allocator, ',');
        try items.print(std.testing.allocator, "{d}", .{i});
    }
    try items.append(std.testing.allocator, ']');
    const st = try batchFor(0, 0, items.items);
    defer freeBatch(st);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(std.testing.allocator);
    try want.appendSlice(std.testing.allocator, "o[");
    for (0..100) |i| {
        if (i > 0) try want.append(std.testing.allocator, ',');
        try want.print(std.testing.allocator, "{d}", .{i + 10});
    }
    try want.append(std.testing.allocator, ']');
    for ([_]u32{ 1, 4, 0 }) |threads| {
        try runBatch(TD, st, "[10]", threads);
        try std.testing.expectEqualStrings(want.items, st.result);
    }
    // The batched parameter can be in the middle.
    const st2 = try batchFor(0, 1, "[1,2,3]");
    defer freeBatch(st2);
    try runBatch(TD, st2, "[100]", 0);
    try std.testing.expectEqualStrings("o[101,102,103]", st2.result);
    try runBatch(TD, st2, "[]", 0);
    try std.testing.expectEqualStrings("e{\"type\":\"TypeError\",\"message\":\"batch: too few arguments for the batched position\"}", st2.result);
}

test "batch reports the first failing item, as a loop would" {
    // div(1, item): items 3 and 70 are zero.
    var items: std.ArrayList(u8) = .empty;
    defer items.deinit(std.testing.allocator);
    try items.append(std.testing.allocator, '[');
    for (0..100) |i| {
        if (i > 0) try items.append(std.testing.allocator, ',');
        try items.appendSlice(std.testing.allocator, if (i == 3 or i == 70) "0" else "2");
    }
    try items.append(std.testing.allocator, ']');
    const st = try batchFor(2, 1, items.items);
    defer freeBatch(st);
    for ([_]u32{ 1, 8 }) |threads| {
        try runBatch(TD, st, "[1]", threads);
        try std.testing.expectEqualStrings("e{\"index\":3,\"type\":\"ZeroDivisionError\",\"message\":\"float division by zero\"}", st.result);
    }
}

test "packed batch items and results match the JSON form" {
    // add(item, 10) with items 0..99 sent packed, results JSON and packed.
    var vals: [100]i64 = undefined;
    for (&vals, 0..) |*v, i| v.* = @intCast(i);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try buf.appendSlice(std.testing.allocator, "{\"$i64\":[0,100]}\x00");
    for (vals) |v| try buf.appendSlice(std.testing.allocator, &std.mem.toBytes(std.mem.nativeToLittle(i64, v)));
    const st = try batchFor(0, 0, buf.items);
    defer freeBatch(st);
    try runBatch(TD, st, "[10]", 4);
    try std.testing.expect(std.mem.startsWith(u8, st.result, "o[10,11,12,"));
    st.packed_results = true;
    for ([_]u32{ 1, 4 }) |threads| {
        try runBatch(TD, st, "[10]", threads);
        try std.testing.expectEqual(@as(usize, 1 + 800), st.result.len);
        try std.testing.expectEqual(@as(u8, 'q'), st.result[0]);
        for (0..100) |i| try std.testing.expectEqual(@as(i64, @intCast(i + 10)), std.mem.readInt(i64, st.result[1 + 8 * i ..][0..8], .little));
    }
    // Errors keep their index in packed mode: div(1, item) with zeros at 3 and 70.
    var fl: [100]f64 = @splat(2);
    fl[3] = 0;
    fl[70] = 0;
    var fbuf: std.ArrayList(u8) = .empty;
    defer fbuf.deinit(std.testing.allocator);
    try fbuf.appendSlice(std.testing.allocator, "{\"$f64\":[0,100]}\x00");
    for (fl) |v| try fbuf.appendSlice(std.testing.allocator, &std.mem.toBytes(std.mem.nativeToLittle(u64, @bitCast(v))));
    const st2 = try batchFor(2, 1, fbuf.items);
    defer freeBatch(st2);
    st2.packed_results = TD.packed_ret[2] != 0;
    try std.testing.expectEqual(@as(u8, 'd'), TD.packed_ret[2]);
    try runBatch(TD, st2, "[1]", 8);
    try std.testing.expectEqualStrings("e{\"index\":3,\"type\":\"ZeroDivisionError\",\"message\":\"float division by zero\"}", st2.result);
    // Float items into an int parameter fail per item, as JSON floats do.
    const st3 = try batchFor(0, 0, "[1.5,2]");
    defer freeBatch(st3);
    try runBatch(TD, st3, "[1]", 1);
    try std.testing.expectEqualStrings("e{\"index\":0,\"type\":\"TypeError\",\"message\":\"argument 1: expected i64\"}", st3.result);
    // Packed items only for number parameters; upper's result stays JSON.
    var ma: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer ma.deinit();
    try std.testing.expect((try batchItems(TD, ma.allocator(), 3, 0, "{\"$i64\":[0,0]}\x00")) == null);
    try std.testing.expect((try batchItems(TD, ma.allocator(), 0, 0, "{\"$i64\":[0,2]}\x00" ++ "12345678")) == null);
    try std.testing.expect((try batchItems(TD, ma.allocator(), 0, 0, "{\"x\":1}")) == null);
    try std.testing.expectEqual(@as(u8, 0), TD.packed_ret[3]);
    try std.testing.expectEqual(@as(u32, 0b11), TD.scalar_masks[0]);
    try std.testing.expectEqual(@as(u32, 0), TD.scalar_masks[3]);
}

test "batch probe: items after the probe and errors after it" {
    // div(1, item) over 3000 items, zeros at 1500 and 2900; then add over 3000.
    var items: std.ArrayList(u8) = .empty;
    defer items.deinit(std.testing.allocator);
    try items.append(std.testing.allocator, '[');
    for (0..3000) |i| {
        if (i > 0) try items.append(std.testing.allocator, ',');
        try items.appendSlice(std.testing.allocator, if (i == 1500 or i == 2900) "0" else "4");
    }
    try items.append(std.testing.allocator, ']');
    const st = try batchFor(2, 1, items.items);
    defer freeBatch(st);
    for ([_]u32{ 0, 1, 7 }) |threads| {
        try runBatch(TD, st, "[1]", threads);
        try std.testing.expectEqualStrings("e{\"index\":1500,\"type\":\"ZeroDivisionError\",\"message\":\"float division by zero\"}", st.result);
    }
    const st2 = try batchFor(0, 0, items.items);
    defer freeBatch(st2);
    st2.packed_results = true;
    try runBatch(TD, st2, "[1]", 0);
    for (0..3000) |i| try std.testing.expectEqual(@as(i64, if (i == 1500 or i == 2900) 1 else 5), std.mem.readInt(i64, st2.result[1 + 8 * i ..][0..8], .little));
}

test "pinned random matches CPython after random.seed(0)" {
    var g = Mt19937.pythonSeed0();
    try std.testing.expectEqual(@as(f64, 0.8444218515250481), g.float());
    try std.testing.expectEqual(@as(f64, 0.7579544029403025), g.float());
    try std.testing.expectEqual(@as(f64, 0.420571580830845), g.float());
    g = Mt19937.pythonSeed0();
    for ([_]u64{ 6, 6, 0, 4, 8, 7, 6, 4 }) |want| try std.testing.expectEqual(want, g.below(10));
    g = Mt19937.pythonSeed0();
    try std.testing.expectEqual(@as(u64, 3626764237), g.bits(32));
    try std.testing.expectEqual(@as(u64, 834878271422), g.bits(40));
    try std.testing.expectEqual(@as(u64, 463385069186), g.below(1_000_000_000_000));
    pinExport(1);
    defer pinExport(0);
    pinned_rng = Mt19937.pythonSeed0();
    try std.testing.expectEqual(@as(i64, 6), randint(0, 9));
    try std.testing.expectEqual(pinned_seconds, time());
}
