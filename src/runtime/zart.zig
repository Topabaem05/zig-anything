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

/// A live object of a ported class: its own arena (the Allocator its init
/// got, freed with it) and the struct.
const ObjBox = struct {
    class_id: u32,
    arena: std.heap.ArenaAllocator,
    ptr: *anyopaque,
    free: *const fn (*ObjBox) void,
};

fn freeAs(comptime T: type) fn (*ObjBox) void {
    return struct {
        fn f(box: *ObjBox) void {
            const self: *T = @ptrCast(@alignCast(box.ptr));
            if (comptime @hasDecl(T, "deinit")) self.deinit();
            box.arena.deinit();
            allocator.destroy(box);
        }
    }.f;
}

/// A box for a new object of class `id` (type T) with room for the struct;
/// init has not run yet, so on failure give it to dropBox, not box.free.
fn newBox(comptime T: type, id: u32) Allocator.Error!*ObjBox {
    const box = try allocator.create(ObjBox);
    box.* = .{ .class_id = id, .arena = .init(allocator), .ptr = undefined, .free = &freeAs(T) };
    box.ptr = box.arena.allocator().create(T) catch |e| {
        dropBox(box);
        return e;
    };
    return box;
}

fn dropBox(box: *ObjBox) void {
    box.arena.deinit();
    allocator.destroy(box);
}

/// Index of the first parameter of `f` from `start` on that the caller
/// passes: an Allocator at `start` is filled in by zart.
fn firstArg(comptime f: anytype, comptime start: usize) usize {
    const ps = @typeInfo(@TypeOf(f)).@"fn".param_types;
    return if (ps.len > start and ps[start].? == Allocator) start + 1 else start;
}

/// True when every caller-passed parameter of `f` (from `start`) passes `ok`.
fn argsOk(comptime f: anytype, comptime start: usize, comptime ok: fn (type) bool) bool {
    const ps = @typeInfo(@TypeOf(f)).@"fn".param_types;
    if (ps.len - firstArg(f, start) > 16) return false;
    for (ps[firstArg(f, start)..]) |p| if (!ok(p.?)) return false;
    return true;
}

fn retOk(comptime f: anytype, comptime ok: fn (type) bool) bool {
    const R = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    return ok(if (@typeInfo(R) == .error_union) @typeInfo(R).error_union.payload else R);
}

/// The struct type of class `k` of D, or void for a function.
fn ClassOf(comptime D: type, comptime k: usize) type {
    return if (isFnDecl(D.PortType, D.functions[k])) void else @field(D.PortType, D.functions[k]);
}

/// Decodes `args` into the parameters of `f` from index `start` on (an
/// Allocator parameter there gets `alloc`). On a bad argument writes the
/// TypeError to `w` and returns false.
fn decodeInto(comptime f: anytype, comptime start: usize, call_args: *std.meta.ArgsTuple(@TypeOf(f)), alloc: Allocator, arena: Allocator, args: []const Value, w: *Writer) !bool {
    const info = @typeInfo(@TypeOf(f)).@"fn";
    const takes_alloc = info.param_types.len > start and info.param_types[start].? == Allocator;
    const first = start + @intFromBool(takes_alloc);
    const want = info.param_types.len - first;
    if (args.len != want) {
        var buf: [96]u8 = undefined;
        try writeErr(w, "TypeError", std.fmt.bufPrint(&buf, "expected {d} arguments, got {d}", .{ want, args.len }) catch "wrong number of arguments");
        return false;
    }
    if (takes_alloc) call_args[start] = alloc;
    inline for (info.param_types[first..], first..) |p, i| {
        call_args[i] = decode(p.?, arena, args[i - first]) catch |e| switch (e) {
            error.TypeError => {
                var buf: [160]u8 = undefined;
                try writeErr(w, "TypeError", std.fmt.bufPrint(&buf, "argument {d}: expected {s}", .{ i - first + 1, @typeName(p.?) }) catch "bad argument");
                return false;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    return true;
}

/// Runs T.init into `ptr` (an Allocator parameter gets the object's own
/// arena `oa`). Returns false after writing an error to `w`.
fn invokeInit(comptime T: type, oa: Allocator, ptr: *T, arena: Allocator, args: []const Value, w: *Writer) !bool {
    if (comptime !@hasDecl(T, "init")) {
        try writeErr(w, "TypeError", "the port's struct has no init");
        return false;
    }
    const f = T.init;
    var call_args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
    if (!try decodeInto(f, 0, &call_args, oa, arena, args, w)) return false;
    msg_len = 0;
    const R = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    ptr.* = if (@typeInfo(R) == .error_union)
        @call(.auto, f, call_args) catch |err| {
            try writeErr(w, @errorName(err), msg_buf[0..msg_len]);
            return false;
        }
    else
        @call(.auto, f, call_args);
    return true;
}

/// Calls method `f` of `self` (an Allocator after self gets the per-call arena).
fn invokeMethod(comptime T: type, comptime f: anytype, self: *T, arena: Allocator, args: []const Value, w: *Writer) !void {
    var call_args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
    call_args[0] = self;
    if (!try decodeInto(f, 1, &call_args, arena, arena, args, w)) return;
    msg_len = 0;
    const R = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    const result = if (@typeInfo(R) == .error_union)
        @call(.auto, f, call_args) catch |err| return writeErr(w, @errorName(err), msg_buf[0..msg_len])
    else
        @call(.auto, f, call_args);
    try w.writeAll("{\"ok\":");
    try encode(w, result);
    try w.writeByte('}');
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
/// call, see Retain) and the last result.
const Scratch = struct {
    arena: std.heap.ArenaAllocator,
    last: []const u8 = &.{},
    retain: Retain = .{},

    fn reset(s: *Scratch) void {
        s.retain.reset(&s.arena);
    }
};

/// How much an arena keeps over a reset: a decaying high-water mark of what
/// it held, so a function that needs 2 MiB per call keeps its 2 MiB (a fixed
/// limit below that unmaps and refaults the rest on every call), and one
/// large call stops being kept after some smaller ones.
const Retain = struct {
    hwm: usize = 0,

    /// Always kept: what a small call needs.
    const floor = 1 << 20;
    /// Never kept: larger calls map their memory each time.
    const cap = 64 << 20;

    fn reset(r: *Retain, arena: *std.heap.ArenaAllocator) void {
        r.hwm = @max(used(arena), r.hwm - r.hwm / 32);
        _ = arena.reset(.{ .retain_with_limit = std.math.clamp(r.hwm + r.hwm / 8, floor, cap) });
    }

    /// Bytes handed out since the last reset. Capacity would count the
    /// buffer kept last time, so the mark could never come down. Reads the
    /// arena's nodes (Zig 0.17); other layouts fall back to capacity.
    fn used(arena: *std.heap.ArenaAllocator) usize {
        const first = arena.state.used_list orelse return 0;
        const N = @TypeOf(first.*);
        if (comptime !(@hasField(N, "end_index") and @hasField(N, "size") and @hasField(N, "next") and @bitSizeOf(@FieldType(N, "size")) == @bitSizeOf(usize)))
            return arena.queryCapacity();
        var total: usize = 0;
        var it: ?*N = first;
        while (it) |node| : (it = node.next) {
            const size = @as(usize, @bitCast(node.size)) & ~@as(usize, 1);
            total += @min(node.end_index, size -| @sizeOf(N));
        }
        return total;
    }
};

threadlocal var scratch: ?Scratch = null;

fn scratchState() *Scratch {
    if (scratch == null) scratch = .{ .arena = .init(allocator) };
    return &scratch.?;
}

/// True when `Port.n` is a function (else a ported class: a struct type).
fn isFnDecl(comptime Port: type, comptime n: []const u8) bool {
    return @typeInfo(@TypeOf(@field(Port, n))) == .@"fn";
}

/// True when `f` is a method of T: its first parameter is *T or *const T.
fn isMethod(comptime T: type, comptime f: anytype) bool {
    const info = @typeInfo(@TypeOf(f));
    if (info != .@"fn" or info.@"fn".param_types.len == 0) return false;
    const P = info.@"fn".param_types[0] orelse return false;
    return P == *T or P == *const T;
}

/// Dispatcher over the listed public functions of `Port`.
pub fn Dispatch(comptime Port: type, comptime names: []const []const u8) type {
    return struct {
        pub const functions = names;
        pub const PortType = Port;
        pub const packed_masks: [names.len]u32 = blk: {
            var m: [names.len]u32 = undefined;
            for (names, 0..) |n, i| m[i] = if (isFnDecl(Port, n)) argMask(@field(Port, n), takesPacked) else 0;
            break :blk m;
        };
        /// Bit i: argument i is a number (or an optional one), so batch items
        /// for it may arrive packed.
        pub const scalar_masks: [names.len]u32 = blk: {
            var m: [names.len]u32 = undefined;
            for (names, 0..) |n, i| m[i] = if (isFnDecl(Port, n)) argMask(@field(Port, n), isScalar) else 0;
            break :blk m;
        };
        /// 'q' (i64) or 'd' (f64) when function i can return packed results, else 0.
        pub const packed_ret: [names.len]u8 = blk: {
            var m: [names.len]u8 = undefined;
            for (names, 0..) |n, i| m[i] = if (!isFnDecl(Port, n)) 0 else if (PackedRet(@field(Port, n))) |N| (if (N == i64) 'q' else 'd') else 0;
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
            s.reset();
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            const arena = s.arena.allocator();
            var out: Writer.Allocating = .init(arena);
            inline for (names, 0..) |n, k| {
                if (k == id) {
                    if (comptime !isFnDecl(Port, n)) return "{\"err\":{\"type\":\"TypeError\",\"message\":\"a class is not a function\"}}";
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
            s.reset();
            // A pinned run starts every call from the same random state, as
            // the drivers do for the original (random.seed(0) per call).
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            const arena = s.arena.allocator();
            var out: Writer.Allocating = .init(arena);
            callInner(arena, name, input, &out.writer) catch return error.OutOfMemory;
            s.last = out.written();
            return s.last;
        }

        /// Constructs class `id` (Port.<name>.init) from a JSON argument array.
        /// Success: {"ok": <handle>}; the object lives until freeObject.
        pub fn newObject(id: u32, input: []const u8) Allocator.Error![]const u8 {
            const s = scratchState();
            s.reset();
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            const arena = s.arena.allocator();
            var out: Writer.Allocating = .init(arena);
            newInner(id, arena, input, &out.writer) catch return error.OutOfMemory;
            s.last = out.written();
            return s.last;
        }

        fn newInner(id: u32, arena: Allocator, input: []const u8, w: *Writer) !void {
            const args = std.json.parseFromSliceLeaky(Value, arena, input, .{}) catch
                return writeErr(w, "ZartProtocolError", "arguments are not valid JSON");
            if (args != .array) return writeErr(w, "ZartProtocolError", "arguments must be a JSON array");
            inline for (names, 0..) |n, k| {
                if (comptime !isFnDecl(Port, n)) if (k == id) {
                    const T = @field(Port, n);
                    const box = try allocator.create(ObjBox);
                    box.* = .{ .class_id = id, .arena = .init(allocator), .ptr = undefined, .free = &freeAs(T) };
                    const oa = box.arena.allocator();
                    const ptr = try oa.create(T);
                    var bits: u64 = 0;
                    _ = &bits;
                    const ok = try invokeInit(T, oa, ptr, arena, args.array.items, w);
                    if (!ok) {
                        box.arena.deinit();
                        allocator.destroy(box);
                        return;
                    }
                    box.ptr = ptr;
                    _ = statAdd(&stats.calls, 1);
                    try w.writeAll("{\"ok\":");
                    try writeInt(w, @intFromPtr(box));
                    try w.writeByte('}');
                    return;
                };
            }
            return writeErr(w, "ZartUnknownFunction", "not a class");
        }

        /// Calls method `method` of object `h` with a JSON argument array.
        pub fn callObject(h: usize, method: []const u8, input: []const u8) Allocator.Error![]const u8 {
            const s = scratchState();
            s.reset();
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            const arena = s.arena.allocator();
            var out: Writer.Allocating = .init(arena);
            callObjInner(h, method, arena, input, &out.writer) catch return error.OutOfMemory;
            s.last = out.written();
            return s.last;
        }

        fn callObjInner(h: usize, method: []const u8, arena: Allocator, input: []const u8, w: *Writer) !void {
            const box: *ObjBox = @ptrFromInt(h);
            const args = std.json.parseFromSliceLeaky(Value, arena, input, .{}) catch
                return writeErr(w, "ZartProtocolError", "arguments are not valid JSON");
            if (args != .array) return writeErr(w, "ZartProtocolError", "arguments must be a JSON array");
            inline for (names, 0..) |n, k| {
                if (comptime !isFnDecl(Port, n)) if (k == box.class_id) {
                    const T = @field(Port, n);
                    const self: *T = @ptrCast(@alignCast(box.ptr));
                    inline for (@typeInfo(T).@"struct".decl_names) |dn| {
                        const m = @field(T, dn);
                        if (comptime isMethod(T, m)) if (std.mem.eql(u8, dn, method)) {
                            _ = statAdd(&stats.calls, 1);
                            return invokeMethod(T, m, self, arena, args.array.items, w);
                        };
                    }
                    return writeErr(w, "AttributeError", method);
                };
            }
            return writeErr(w, "ZartProtocolError", "bad object");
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
                    if (comptime !isFnDecl(Port, n)) return writeErr(w, "TypeError", "a class is not a function");
                    _ = try invoke(@field(Port, n), arena, args.array.items, w, null);
                    return;
                }
            }
            return writeErr(w, "ZartUnknownFunction", name);
        }
    };
}

// ------------------------------------------------------------ typed calls

/// An argument or the result of za_call_v: 24 bytes in C layout, so any FFI
/// can build an array of them (cgo, JNI, P/Invoke, Fiddle, PHP FFI).
pub const ZaArg = extern struct {
    tag: u32,
    _pad: u32 = 0,
    /// bool (0/1), integer bits, f64 bits, or a pointer.
    a: u64 = 0,
    /// Length (bytes, UTF-16 units or items) for text and lists.
    n: u64 = 0,
};

pub const za_null: u32 = 0;
pub const za_bool: u32 = 1;
pub const za_i64: u32 = 2;
pub const za_u64: u32 = 3;
pub const za_f64: u32 = 4;
/// UTF-8 text: a = pointer, n = bytes.
pub const za_str: u32 = 5;
/// UTF-16 text (Java, C#): a = pointer, n = code units.
pub const za_str16: u32 = 6;
/// A list: a = pointer to n ZaArg.
pub const za_list: u32 = 7;
/// A list of numbers in place: a = pointer to n f64 / n i64.
pub const za_f64s: u32 = 8;
pub const za_i64s: u32 = 9;
/// Results only: a tuple (several return values), a = pointer to n ZaArg.
pub const za_tuple: u32 = 10;

const VError = Allocator.Error || error{NotConverted};

/// The JSON value the host's codec text would have parsed to, so decode()
/// gives the port exactly what the JSON path gives it (errors included).
/// NotConverted: text that is not valid Unicode (the codec sends it as a
/// marker), or an unknown tag; the host then uses the JSON path.
fn argValue(arena: Allocator, x: ZaArg, depth: u32) VError!Value {
    switch (x.tag) {
        za_null => return .null,
        za_bool => return .{ .bool = x.a != 0 },
        za_i64 => return intValue(arena, @as(i64, @bitCast(x.a))),
        za_u64 => return intValue(arena, x.a),
        za_f64 => return .{ .float = @bitCast(x.a) },
        za_str => {
            const s = if (x.n == 0) "" else @as([*]const u8, @ptrFromInt(@as(usize, @intCast(x.a))))[0..@intCast(x.n)];
            if (!std.unicode.utf8ValidateSlice(s)) return error.NotConverted;
            return .{ .string = s };
        },
        za_str16 => {
            const u = if (x.n == 0) &[_]u16{} else @as([*]const u16, @ptrFromInt(@as(usize, @intCast(x.a))))[0..@intCast(x.n)];
            const s = std.unicode.utf16LeToUtf8Alloc(arena, u) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.NotConverted,
            };
            return .{ .string = s };
        },
        za_list, za_f64s, za_i64s => {
            if (depth > 64) return error.NotConverted;
            const n: usize = @intCast(x.n);
            var arr = try std.json.Array.initCapacity(arena, n);
            if (n > 0) {
                const p: usize = @intCast(x.a);
                for (0..n) |i| arr.appendAssumeCapacity(switch (x.tag) {
                    za_list => try argValue(arena, @as([*]const ZaArg, @ptrFromInt(p))[i], depth + 1),
                    za_f64s => .{ .float = @as([*]const f64, @ptrFromInt(p))[i] },
                    else => try intValue(arena, @as([*]const i64, @ptrFromInt(p))[i]),
                });
            }
            return .{ .array = arr };
        },
        else => return error.NotConverted,
    }
}

/// Integers past 2^53 cross JSON as {"$int": "..."} (writeInt), so they
/// get that marker here too.
fn intValue(arena: Allocator, x: anytype) Allocator.Error!Value {
    const v: i128 = x;
    if (v <= max_safe_int and v >= -max_safe_int) return .{ .integer = @intCast(v) };
    var m: std.json.ObjectMap = .empty;
    try m.put(arena, "$int", .{ .string = try std.fmt.allocPrint(arena, "{d}", .{x}) });
    return .{ .object = m };
}

/// Stores `value` in `out` when the host can take it typed: null/void,
/// bool, integers and floats up to 64 bits, valid UTF-8 text, and lists and
/// tuples of those (items in `arena`). False for everything else (then it
/// crosses as JSON).
fn typedOut(arena: Allocator, value: anytype, out: *ZaArg) Allocator.Error!bool {
    const T = @TypeOf(value);
    if (T == Value or T == Bytes or comptime hasHook(T, "zartEncode")) return false;
    switch (@typeInfo(T)) {
        .void => out.* = .{ .tag = za_null },
        .bool => out.* = .{ .tag = za_bool, .a = @intFromBool(value) },
        .int => |i| {
            if (i.bits > 64) return false;
            out.* = if (i.signedness == .signed) .{ .tag = za_i64, .a = @bitCast(@as(i64, value)) } else .{ .tag = za_u64, .a = value };
        },
        .float => |f| {
            if (f.bits > 64) return false;
            out.* = .{ .tag = za_f64, .a = @bitCast(@as(f64, @floatCast(value))) };
        },
        .optional => if (value) |v| return typedOut(arena, v, out) else {
            out.* = .{ .tag = za_null };
        },
        .pointer => |p| {
            if (p.size != .slice) return false;
            if (p.child == u8) {
                if (!std.unicode.utf8ValidateSlice(value)) return false;
                out.* = .{ .tag = za_str, .a = @intFromPtr(value.ptr), .n = value.len };
                return true;
            }
            const items = try arena.alloc(ZaArg, value.len);
            for (value, items) |x, *it| if (!try typedOut(arena, x, it)) return false;
            out.* = .{ .tag = za_list, .a = @intFromPtr(items.ptr), .n = items.len };
        },
        .@"struct" => |st| {
            if (!st.is_tuple) return false;
            const items = try arena.alloc(ZaArg, st.field_names.len);
            inline for (st.field_names, 0..) |name, i| if (!try typedOut(arena, @field(value, name), &items[i])) return false;
            out.* = .{ .tag = za_tuple, .a = @intFromPtr(items.ptr), .n = items.len };
        },
        else => return false,
    }
    return true;
}

/// za_call_v's result codes.
const v_ok: i32 = 0;
const v_err: i32 = 1;
const v_json: i32 = 2;
const v_fallback: i32 = 3;
const v_oom: i32 = -1;

/// Error JSON ({"type","message"}) of a `{"err":...}` text, as the result.
fn vError(text: []const u8, out: *ZaArg) i32 {
    const t = tagged(text);
    out.* = .{ .tag = za_str, .a = @intFromPtr(t.body.ptr), .n = t.body.len };
    return v_err;
}

/// Calls `f` on decoded `args` (decode() as the JSON path does). Typed
/// results go to `out` (v_ok); others as JSON text of the value (v_json);
/// errors as JSON of {"type","message"} (v_err).
fn invokeV(comptime f: anytype, arena: Allocator, args: []const Value, out: *ZaArg) Allocator.Error!i32 {
    const F = @TypeOf(f);
    const info = @typeInfo(F).@"fn";
    var aw: Writer.Allocating = .init(arena);
    const w = &aw.writer;
    const takes_alloc = info.param_types.len > 0 and info.param_types[0].? == Allocator;
    const first = if (takes_alloc) 1 else 0;
    const want = info.param_types.len - first;
    if (args.len != want) {
        var buf: [96]u8 = undefined;
        writeErr(w, "TypeError", std.fmt.bufPrint(&buf, "expected {d} arguments, got {d}", .{ want, args.len }) catch "wrong number of arguments") catch return error.OutOfMemory;
        return vError(aw.written(), out);
    }
    var call_args: std.meta.ArgsTuple(F) = undefined;
    inline for (info.param_types, 0..) |p, i| {
        if (takes_alloc and i == 0) {
            call_args[0] = arena;
        } else {
            call_args[i] = decode(p.?, arena, args[i - first]) catch |e| switch (e) {
                error.TypeError => {
                    var buf: [160]u8 = undefined;
                    writeErr(w, "TypeError", std.fmt.bufPrint(&buf, "argument {d}: expected {s}", .{ i - first + 1, @typeName(p.?) }) catch "bad argument") catch return error.OutOfMemory;
                    return vError(aw.written(), out);
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
    }
    msg_len = 0;
    const R = info.return_type.?;
    const result = if (@typeInfo(R) == .error_union)
        @call(.auto, f, call_args) catch |err| {
            writeErr(w, @errorName(err), msg_buf[0..msg_len]) catch return error.OutOfMemory;
            return vError(aw.written(), out);
        }
    else
        @call(.auto, f, call_args);
    if (try typedOut(arena, result, out)) return v_ok;
    encode(w, result) catch return error.OutOfMemory;
    const text = aw.written();
    out.* = .{ .tag = za_str, .a = @intFromPtr(text.ptr), .n = text.len };
    return v_json;
}

/// za_call_v(id, args, n, out): function `id` (unit.json order) with n
/// typed arguments. Returns 0 (typed result in out), 1 (error: out is the
/// JSON of {"type","message"}), 2 (out is the JSON of the value), 3 (an
/// argument the host must send as JSON instead), or -1 (out of memory).
/// Text in `out` stays valid until the next call on this thread.
fn exportTyped(comptime D: type) void {
    const S = struct {
        fn callV(id: u32, args: [*]const ZaArg, n: u32, out: *ZaArg) callconv(.c) i32 {
            return callTyped(D, id, args[0..n], out);
        }
    };
    @export(&S.callV, .{ .name = "za_call_v" });
}

fn callTyped(comptime D: type, id: u32, args: []const ZaArg, out: *ZaArg) i32 {
    if (id >= D.functions.len) return v_oom;
    const s = scratchState();
    s.reset();
    const arena = s.arena.allocator();
    const vals = arena.alloc(Value, args.len) catch return v_oom;
    for (vals, args) |*v, x| v.* = argValue(arena, x, 0) catch |e| return switch (e) {
        error.NotConverted => v_fallback,
        error.OutOfMemory => v_oom,
    };
    _ = statAdd(&stats.calls, 1);
    if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
    inline for (D.functions, 0..) |nm, k| {
        if (k == id) {
            if (comptime !isFnDecl(D.PortType, nm)) return vError("{\"err\":{\"type\":\"TypeError\",\"message\":\"a class is not a function\"}}", out);
            return invokeV(@field(D.PortType, nm), arena, vals, out) catch v_oom;
        }
    }
    return v_oom;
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
        /// Constructs class `id`; result as za_call_id ('o' + handle number).
        fn objNew(id: u32, ip: [*]const u8, il: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
            const res = D.newObject(id, ip[0..il]) catch return std.math.minInt(i32);
            return copyTagged(res, out, cap);
        }
        /// Calls a method of object `h` by name; result as za_call_id.
        fn objCall(h: usize, np: [*]const u8, nl: u32, ip: [*]const u8, il: u32, out: [*]u8, cap: u32) callconv(.c) i32 {
            if (h == 0) return std.math.minInt(i32);
            const res = D.callObject(h, np[0..nl], ip[0..il]) catch return std.math.minInt(i32);
            return copyTagged(res, out, cap);
        }
        fn objFree(h: usize) callconv(.c) void {
            if (h == 0) return;
            const box: *ObjBox = @ptrFromInt(h);
            box.free(box);
        }
        fn copyTagged(res: []const u8, out: [*]u8, cap: u32) i32 {
            const t = tagged(res);
            const need = t.body.len + 1;
            if (need > std.math.maxInt(i32)) return std.math.minInt(i32);
            if (need > cap) return -@as(i32, @intCast(need));
            out[0] = t.tag;
            @memcpy(out[1..need], t.body);
            return @intCast(need);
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
    @export(&S.objNew, .{ .name = "za_obj_new" });
    @export(&S.objCall, .{ .name = "za_obj_call" });
    @export(&S.objFree, .{ .name = "za_obj_free" });
    @export(&S.packedScalars, .{ .name = "za_packed_scalars" });
    @export(&S.fetch, .{ .name = "za_fetch" });
    @export(&S.free, .{ .name = "za_free" });
    @export(&S.alloc, .{ .name = "za_alloc" });
    @export(&S.version, .{ .name = "za_abi_version" });
    @export(&pinExport, .{ .name = "za_pin" });
    exportBatch(D);
    exportTyped(D);
    if (comptime !builtin.cpu.arch.isWasm()) exportPython(D);
}

// ------------------------------------------------------------ Node-API entry points

// Only the JS units' native build (root src/napi.zig) references these:
// node resolves them when it loads the addon.
const napi_env = ?*opaque {};
const napi_value = ?*opaque {};
const napi_callback_info = ?*opaque {};
const napi_ref = ?*opaque {};
const napi_callback = *const fn (napi_env, napi_callback_info) callconv(.c) napi_value;

extern fn napi_get_cb_info(env: napi_env, info: napi_callback_info, argc: *usize, argv: ?[*]napi_value, this_arg: ?*napi_value, data: ?*?*anyopaque) c_int;
extern fn napi_typeof(env: napi_env, v: napi_value, result: *c_int) c_int;
extern fn napi_get_value_double(env: napi_env, v: napi_value, result: *f64) c_int;
extern fn napi_get_value_bool(env: napi_env, v: napi_value, result: *bool) c_int;
extern fn napi_get_value_string_utf16(env: napi_env, v: napi_value, buf: ?[*]u16, bufsize: usize, result: *usize) c_int;
extern fn napi_is_array(env: napi_env, v: napi_value, result: *bool) c_int;
extern fn napi_get_array_length(env: napi_env, v: napi_value, result: *u32) c_int;
extern fn napi_get_element(env: napi_env, v: napi_value, index: u32, result: *napi_value) c_int;
extern fn napi_has_element(env: napi_env, v: napi_value, index: u32, result: *bool) c_int;
extern fn napi_create_double(env: napi_env, x: f64, result: *napi_value) c_int;
extern fn napi_create_string_utf8(env: napi_env, s: [*]const u8, len: usize, result: *napi_value) c_int;
extern fn napi_create_array_with_length(env: napi_env, len: usize, result: *napi_value) c_int;
extern fn napi_set_element(env: napi_env, arr: napi_value, index: u32, v: napi_value) c_int;
extern fn napi_get_boolean(env: napi_env, x: bool, result: *napi_value) c_int;
extern fn napi_get_null(env: napi_env, result: *napi_value) c_int;
extern fn napi_get_undefined(env: napi_env, result: *napi_value) c_int;
extern fn napi_create_object(env: napi_env, result: *napi_value) c_int;
extern fn napi_set_named_property(env: napi_env, obj: napi_value, name: [*:0]const u8, v: napi_value) c_int;
extern fn napi_create_function(env: napi_env, name: ?[*]const u8, len: usize, cb: napi_callback, data: ?*anyopaque, result: *napi_value) c_int;
extern fn napi_call_function(env: napi_env, recv: napi_value, func: napi_value, argc: usize, argv: ?[*]const napi_value, result: *napi_value) c_int;
extern fn napi_create_reference(env: napi_env, v: napi_value, count: u32, result: *napi_ref) c_int;
extern fn napi_get_reference_value(env: napi_env, ref: napi_ref, result: *napi_value) c_int;
const napi_finalize = *const fn (napi_env, ?*anyopaque, ?*anyopaque) callconv(.c) void;
extern fn napi_create_external(env: napi_env, data: ?*anyopaque, finalize_cb: ?napi_finalize, hint: ?*anyopaque, result: *napi_value) c_int;
extern fn napi_get_value_external(env: napi_env, v: napi_value, result: *?*anyopaque) c_int;
extern fn napi_create_arraybuffer(env: napi_env, byte_length: usize, data: *?*anyopaque, result: *napi_value) c_int;
extern fn napi_create_typedarray(env: napi_env, kind: c_int, length: usize, arraybuffer: napi_value, byte_offset: usize, result: *napi_value) c_int;
extern fn napi_get_value_uint32(env: napi_env, v: napi_value, result: *u32) c_int;
extern fn napi_set_instance_data(env: napi_env, data: ?*anyopaque, finalize_cb: ?napi_finalize, hint: ?*anyopaque) c_int;
extern fn napi_get_instance_data(env: napi_env, data: *?*anyopaque) c_int;
extern fn napi_delete_reference(env: napi_env, ref: napi_ref) c_int;
extern fn napi_is_typedarray(env: napi_env, v: napi_value, result: *bool) c_int;
extern fn napi_wrap(env: napi_env, obj: napi_value, native: ?*anyopaque, finalize_cb: ?napi_finalize, hint: ?*anyopaque, result: ?*napi_ref) c_int;
extern fn napi_unwrap(env: napi_env, obj: napi_value, result: *?*anyopaque) c_int;
extern fn napi_get_value_string_utf8(env: napi_env, v: napi_value, buf: ?[*]u8, bufsize: usize, result: *usize) c_int;
extern fn napi_get_typedarray_info(env: napi_env, v: napi_value, kind: *c_int, length: *usize, data: *?*anyopaque, arraybuffer: ?*napi_value, byte_offset: ?*usize) c_int;

const NAPI_UNDEFINED = 0;
const NAPI_NULL = 1;
const NAPI_BOOLEAN = 2;
const NAPI_NUMBER = 3;
const NAPI_STRING = 4;

const NAPI_UINT8_ARRAY = 1;
const NAPI_FLOAT64_ARRAY = 8;
const NAPI_BIGINT64_ARRAY = 9;
const NAPI_BIGUINT64_ARRAY = 10;

/// The wrapper's JS functions: the JSON path (name, args), the error
/// raiser (name, message) and the codec decoder (json text). One set per
/// environment (napi instance data): the main thread and every worker
/// thread that loads the addon have their own.
const JsHost = struct {
    json_path: napi_ref = null,
    raise: napi_ref = null,
    decode: napi_ref = null,
    /// For objects: the JSON text of an argument array, and the value of a
    /// {"ok":...} / {"err":...} result (or its error thrown). Null from a
    /// wrapper without objects in the addon.
    encode: napi_ref = null,
    result: napi_ref = null,
};

const no_js_host: JsHost = .{};

fn jsHost(env: napi_env) *const JsHost {
    var p: ?*anyopaque = null;
    _ = napi_get_instance_data(env, &p);
    return if (p) |h| @ptrCast(@alignCast(h)) else &no_js_host;
}

/// Argument types the native entry converts exactly as the JSON path would.
/// JS numbers always cross JSON in float form, so integer parameters
/// (a TypeError there) keep the JSON path.
fn jsArgOk(comptime T: type) bool {
    if (T == Value or T == Bytes or hasHook(T, "zartDecode")) return false;
    return switch (@typeInfo(T)) {
        .bool, .float => true,
        .optional => |o| jsArgOk(o.child),
        .pointer => |p| p.size == .slice and (p.child == u8 or jsArgOk(p.child)),
        else => false,
    };
}

fn jsNative(comptime f: anytype) bool {
    const info = @typeInfo(@TypeOf(f)).@"fn";
    const first = if (info.param_types.len > 0 and info.param_types[0].? == Allocator) 1 else 0;
    if (info.param_types.len - first > 16) return false;
    for (info.param_types[first..]) |p| if (!jsArgOk(p.?)) return false;
    return true;
}

fn jsDecode(comptime T: type, env: napi_env, arena: Allocator, v: napi_value) PyDecodeError!T {
    var t: c_int = 0;
    if (napi_typeof(env, v, &t) != 0) return error.Unsupported;
    switch (@typeInfo(T)) {
        .bool => {
            if (t != NAPI_BOOLEAN) return error.Unsupported;
            var b = false;
            _ = napi_get_value_bool(env, v, &b);
            return b;
        },
        .float => {
            if (t != NAPI_NUMBER) return error.Unsupported;
            var d: f64 = 0;
            _ = napi_get_value_double(env, v, &d);
            return @floatCast(d);
        },
        .optional => |o| return if (t == NAPI_NULL) null else try jsDecode(o.child, env, arena, v),
        .pointer => |p| {
            if (p.child == u8) {
                if (t != NAPI_STRING) return error.Unsupported;
                var n: usize = 0;
                if (napi_get_value_string_utf16(env, v, null, 0, &n) != 0) return error.Unsupported;
                const units = try arena.alloc(u16, n + 1);
                var got: usize = 0;
                _ = napi_get_value_string_utf16(env, v, units.ptr, n + 1, &got);
                // A lone surrogate crosses JSON as $str16: the JSON path decides.
                return std.unicode.utf16LeToUtf8Alloc(arena, units[0..got]) catch |e| switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.Unsupported,
                };
            }
            var is_arr = false;
            if (napi_is_array(env, v, &is_arr) != 0 or !is_arr) return error.Unsupported;
            var n: u32 = 0;
            _ = napi_get_array_length(env, v, &n);
            const out = try arena.alloc(p.child, n);
            for (out, 0..) |*x, i| {
                // A hole crosses JSON as $undef: the JSON path decides.
                var has = false;
                _ = napi_has_element(env, v, @intCast(i), &has);
                if (!has) return error.Unsupported;
                var e: napi_value = null;
                _ = napi_get_element(env, v, @intCast(i), &e);
                x.* = try jsDecode(p.child, env, arena, e);
            }
            return out;
        },
        else => comptime unreachable,
    }
}

/// How the wrapper packs a parameter of type T: 2 for a slice of f64 (one
/// Float64Array instead of a JS array read element by element), 1 for an
/// f64 (batch items only: one Float64Array for all of them), else 0.
fn jsPackKind(comptime T: type) u8 {
    if (T == f64) return 1;
    return switch (@typeInfo(T)) {
        .pointer => |p| if (p.size == .slice and p.child == f64) 2 else 0,
        else => 0,
    };
}

/// The elements of a Float64Array, or null for any other value.
fn jsF64View(env: napi_env, v: napi_value) ?[]const f64 {
    var is_ta = false;
    if (napi_is_typedarray(env, v, &is_ta) != 0 or !is_ta) return null;
    var kind: c_int = 0;
    var len: usize = 0;
    var data: ?*anyopaque = null;
    if (napi_get_typedarray_info(env, v, &kind, &len, &data, null, null) != 0 or kind != NAPI_FLOAT64_ARRAY) return null;
    if (len == 0) return &.{};
    const p: [*]const f64 = @ptrCast(@alignCast(data.?));
    return p[0..len];
}

/// A top-level argument: a slice of f64 may come packed as a Float64Array
/// (the wrapper sends a user's own typed array to the JSON path, so only
/// packed ones arrive here). A const slice reads the array in place; the
/// call ends before the wrapper drops it.
fn jsDecodeArg(comptime T: type, env: napi_env, arena: Allocator, v: napi_value) PyDecodeError!T {
    if (comptime jsPackKind(T) == 2) if (jsF64View(env, v)) |xs| {
        return if (comptime @typeInfo(T).pointer.attrs.@"const") xs else try arena.dupe(f64, xs);
    };
    return jsDecode(T, env, arena, v);
}

/// True when `value` can be built as a JS value directly with the result
/// the JSON path's decoder would give (else the result crosses as JSON).
fn jsDirect(value: anytype) bool {
    const T = @TypeOf(value);
    if (T == Value or T == Bytes or comptime hasHook(T, "zartEncode")) return false;
    return switch (@typeInfo(T)) {
        .void, .bool, .float => true,
        .int => @as(i128, value) <= max_safe_int and @as(i128, value) >= -max_safe_int,
        .optional => if (value) |x| jsDirect(x) else true,
        .pointer => |p| blk: {
            if (p.size != .slice) break :blk false;
            if (p.child == u8) break :blk std.unicode.utf8ValidateSlice(value);
            for (value) |x| if (!jsDirect(x)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

fn jsBuild(env: napi_env, value: anytype) napi_value {
    const T = @TypeOf(value);
    var r: napi_value = null;
    switch (@typeInfo(T)) {
        .void => _ = napi_get_null(env, &r),
        .bool => _ = napi_get_boolean(env, value, &r),
        .float => _ = napi_create_double(env, @floatCast(value), &r),
        .int => _ = napi_create_double(env, @floatFromInt(value), &r),
        .optional => if (value) |x| return jsBuild(env, x) else {
            _ = napi_get_null(env, &r);
        },
        .pointer => |p| {
            if (p.child == u8) {
                _ = napi_create_string_utf8(env, value.ptr, value.len, &r);
            } else {
                _ = napi_create_array_with_length(env, value.len, &r);
                for (value, 0..) |x, i| _ = napi_set_element(env, r, @intCast(i), jsBuild(env, x));
            }
        },
        else => _ = napi_get_null(env, &r),
    }
    return r;
}

fn jsRef(env: napi_env, ref: napi_ref) napi_value {
    var v: napi_value = null;
    _ = napi_get_reference_value(env, ref, &v);
    return v;
}

fn jsCall(env: napi_env, func: napi_value, args: []const napi_value) napi_value {
    var recv: napi_value = null;
    _ = napi_get_undefined(env, &recv);
    var r: napi_value = null;
    // A throwing callee leaves its exception pending: returning null passes it on.
    if (napi_call_function(env, recv, func, args.len, args.ptr, &r) != 0) return null;
    return r;
}

fn jsString(env: napi_env, s: []const u8) napi_value {
    var r: napi_value = null;
    _ = napi_create_string_utf8(env, s.ptr, s.len, &r);
    return r;
}

/// The call through the JSON path: json_path(name, [args...]).
fn jsFallback(env: napi_env, name: []const u8, argv: []const napi_value) napi_value {
    var arr: napi_value = null;
    _ = napi_create_array_with_length(env, argv.len, &arr);
    for (argv, 0..) |x, i| _ = napi_set_element(env, arr, @intCast(i), x);
    return jsCall(env, jsRef(env, jsHost(env).json_path), &.{ jsString(env, name), arr });
}

fn NapiEntry(comptime D: type, comptime k: usize) type {
    return struct {
        const f = @field(D.PortType, D.functions[k]);
        fn call(env: napi_env, info: napi_callback_info) callconv(.c) napi_value {
            const finfo = @typeInfo(@TypeOf(f)).@"fn";
            const takes_alloc = finfo.param_types.len > 0 and finfo.param_types[0].? == Allocator;
            const first = if (takes_alloc) 1 else 0;
            const want = finfo.param_types.len - first;
            var argv: [17]napi_value = @splat(null);
            var argc: usize = argv.len;
            _ = napi_get_cb_info(env, info, &argc, &argv, null, null);
            const given = argv[0..@min(argc, argv.len)];
            if (argc != want) return jsFallback(env, D.functions[k], given);
            const s = scratchState();
            s.reset();
            const arena = s.arena.allocator();
            var call_args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
            inline for (finfo.param_types, 0..) |p, i| {
                if (takes_alloc and i == 0) {
                    call_args[0] = arena;
                } else {
                    call_args[i] = jsDecodeArg(p.?, env, arena, argv[i - first]) catch return jsFallback(env, D.functions[k], given);
                }
            }
            _ = statAdd(&stats.calls, 1);
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            msg_len = 0;
            const R = finfo.return_type.?;
            const result = if (@typeInfo(R) == .error_union)
                @call(.auto, f, call_args) catch |err| {
                    const name = @errorName(err);
                    return jsRaise(env, name, msg_buf[0..msg_len]);
                }
            else
                @call(.auto, f, call_args);
            if (jsDirect(result)) return jsBuild(env, result);
            // Big integers, bytes, tuples, structs: as JSON, through the codec.
            var out: Writer.Allocating = .init(arena);
            encode(&out.writer, result) catch return null;
            return jsCall(env, jsRef(env, jsHost(env).decode), &.{jsString(env, out.written())});
        }
    };
}

// ---- objects of ported classes

/// JSON text of an argument array, from the wrapper's encode. It lives in
/// the general allocator's memory: the JSON-path call resets the scratch
/// arena before it reads its input.
const JsonArgs = struct {
    buf: []u8,
    len: usize,
    fn text(a: JsonArgs) []const u8 {
        return a.buf[0..a.len];
    }
    fn deinit(a: JsonArgs) void {
        allocator.free(a.buf);
    }
};

/// Null with a JS exception pending.
fn jsArgsJson(env: napi_env, argv: []const napi_value) ?JsonArgs {
    const h = jsHost(env);
    if (h.encode == null) {
        _ = jsRaise(env, "TypeError", "zig-anything: the wrapper is older than the addon (refresh the unit)");
        return null;
    }
    var arr: napi_value = null;
    _ = napi_create_array_with_length(env, argv.len, &arr);
    for (argv, 0..) |x, i| _ = napi_set_element(env, arr, @intCast(i), x);
    const sv = jsCall(env, jsRef(env, h.encode), &.{arr}) orelse return null;
    var n: usize = 0;
    if (napi_get_value_string_utf8(env, sv, null, 0, &n) != 0) {
        _ = jsRaise(env, "TypeError", "zig-anything: arguments did not encode");
        return null;
    }
    const buf = allocator.alloc(u8, n + 1) catch {
        _ = jsNoMemory(env);
        return null;
    };
    var got: usize = 0;
    _ = napi_get_value_string_utf8(env, sv, buf.ptr, n + 1, &got);
    return .{ .buf = buf, .len = got };
}

/// The value of a JSON-path result ({"ok":...}), or its error thrown.
fn jsResult(env: napi_env, res: []const u8) napi_value {
    return jsCall(env, jsRef(env, jsHost(env).result), &.{jsString(env, res)});
}

fn jsNotObject(comptime D: type, comptime k: usize, env: napi_env) napi_value {
    return jsRaise(env, "TypeError", "zig-anything: not an object of class " ++ D.functions[k] ++ " in the port");
}

/// The constructor of class `k`: new(target, ...args) builds the object in
/// the addon and ties it to `target` (napi_wrap), which frees it when
/// collected.
fn JsObjEntries(comptime D: type, comptime k: usize) type {
    return struct {
        const T = ClassOf(D, k);
        const native_init = @hasDecl(T, "init") and argsOk(T.init, 0, jsArgOk);
        const Made = union(enum) { box: *ObjBox, fallback, thrown };

        fn new(env: napi_env, info: napi_callback_info) callconv(.c) napi_value {
            var argv: [33]napi_value = @splat(null);
            var argc: usize = argv.len;
            _ = napi_get_cb_info(env, info, &argc, &argv, null, null);
            if (argc < 1 or argc > argv.len) return jsRaise(env, "RangeError", "zig-anything: too many arguments");
            const target = argv[0];
            const given = argv[1..argc];
            const made: Made = if (comptime native_init) native(env, given) else .fallback;
            const box = switch (made) {
                .box => |b| b,
                .thrown => return null,
                .fallback => viaJson(env, given) orelse return null,
            };
            if (napi_wrap(env, target, box, &finalize, null, null) != 0) {
                box.free(box);
                return jsRaise(env, "TypeError", "zig-anything: cannot tie the object to its JS object");
            }
            return jsUndefined(env);
        }

        fn native(env: napi_env, given: []const napi_value) Made {
            const f = T.init;
            const info = @typeInfo(@TypeOf(f)).@"fn";
            const first = comptime firstArg(f, 0);
            if (given.len != info.param_types.len - first) return .fallback;
            const s = scratchState();
            s.reset();
            const arena = s.arena.allocator();
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            const box = newBox(T, k) catch {
                _ = jsNoMemory(env);
                return .thrown;
            };
            var call_args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
            inline for (info.param_types, 0..) |p, i| {
                if (i < first) {
                    call_args[i] = box.arena.allocator();
                } else {
                    call_args[i] = jsDecode(p.?, env, arena, given[i - first]) catch |e| {
                        dropBox(box);
                        switch (e) {
                            error.Unsupported => return .fallback,
                            error.OutOfMemory => {
                                _ = jsNoMemory(env);
                                return .thrown;
                            },
                        }
                    };
                }
            }
            msg_len = 0;
            const ptr: *T = @ptrCast(@alignCast(box.ptr));
            const R = info.return_type.?;
            ptr.* = if (@typeInfo(R) == .error_union)
                @call(.auto, f, call_args) catch |err| {
                    dropBox(box);
                    _ = jsRaise(env, @errorName(err), msg_buf[0..msg_len]);
                    return .thrown;
                }
            else
                @call(.auto, f, call_args);
            _ = statAdd(&stats.calls, 1);
            return .{ .box = box };
        }

        fn viaJson(env: napi_env, given: []const napi_value) ?*ObjBox {
            const a = jsArgsJson(env, given) orelse return null;
            defer a.deinit();
            const res = D.newObject(k, a.text()) catch {
                _ = jsNoMemory(env);
                return null;
            };
            const t = tagged(res);
            if (t.tag != 'o') {
                _ = jsResult(env, res);
                return null;
            }
            const h = std.fmt.parseInt(usize, t.body, 10) catch {
                _ = jsRaise(env, "ZartProtocolError", "bad object handle");
                return null;
            };
            return @ptrFromInt(h);
        }

        fn finalize(_: napi_env, data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const box: *ObjBox = @ptrCast(@alignCast(data orelse return));
            box.free(box);
        }
    };
}

/// Method `dn` of class `k`, set on the proxy class's prototype: `this` is
/// the JS object, and napi_unwrap gives its object in the addon. Arguments
/// it cannot convert as the JSON path would go through that path, still
/// in the addon (the object lives here).
fn JsMethodEntry(comptime D: type, comptime k: usize, comptime dn: []const u8) type {
    return struct {
        const T = ClassOf(D, k);
        const m = @field(T, dn);
        const native_ok = argsOk(m, 1, jsArgOk);

        fn call(env: napi_env, info: napi_callback_info) callconv(.c) napi_value {
            var argv: [33]napi_value = @splat(null);
            var argc: usize = argv.len;
            var this: napi_value = null;
            _ = napi_get_cb_info(env, info, &argc, &argv, &this, null);
            if (argc > argv.len) return jsRaise(env, "RangeError", "zig-anything: too many arguments");
            const given = argv[0..argc];
            var p: ?*anyopaque = null;
            if (napi_unwrap(env, this, &p) != 0 or p == null) return jsNotObject(D, k, env);
            const box: *ObjBox = @ptrCast(@alignCast(p.?));
            if (box.class_id != k) return jsNotObject(D, k, env);
            if (comptime native_ok) {
                var out: napi_value = null;
                if (native(env, box, given, &out)) return out;
            }
            const a = jsArgsJson(env, given) orelse return null;
            defer a.deinit();
            const res = D.callObject(@intFromPtr(box), dn, a.text()) catch return jsNoMemory(env);
            return jsResult(env, res);
        }

        /// False when the call takes the JSON path instead.
        fn native(env: napi_env, box: *ObjBox, given: []const napi_value, out: *napi_value) bool {
            const info = @typeInfo(@TypeOf(m)).@"fn";
            const first = comptime firstArg(m, 1);
            if (given.len != info.param_types.len - first) return false;
            const s = scratchState();
            s.reset();
            const arena = s.arena.allocator();
            var call_args: std.meta.ArgsTuple(@TypeOf(m)) = undefined;
            call_args[0] = @ptrCast(@alignCast(box.ptr));
            inline for (info.param_types[1..], 1..) |pt, i| {
                if (i < first) {
                    call_args[i] = arena;
                } else {
                    call_args[i] = jsDecode(pt.?, env, arena, given[i - first]) catch |e| switch (e) {
                        error.Unsupported => return false,
                        error.OutOfMemory => {
                            out.* = jsNoMemory(env);
                            return true;
                        },
                    };
                }
            }
            _ = statAdd(&stats.calls, 1);
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            msg_len = 0;
            const R = info.return_type.?;
            const result = if (@typeInfo(R) == .error_union)
                @call(.auto, m, call_args) catch |err| {
                    out.* = jsRaise(env, @errorName(err), msg_buf[0..msg_len]);
                    return true;
                }
            else
                @call(.auto, m, call_args);
            if (jsDirect(result)) {
                out.* = jsBuild(env, result);
                return true;
            }
            var w: Writer.Allocating = .init(arena);
            encode(&w.writer, result) catch {
                out.* = jsNoMemory(env);
                return true;
            };
            out.* = jsCall(env, jsRef(env, jsHost(env).decode), &.{jsString(env, w.written())});
            return true;
        }
    };
}

fn jsRaise(env: napi_env, name: []const u8, msg: []const u8) napi_value {
    return jsCall(env, jsRef(env, jsHost(env).raise), &.{ jsString(env, name), jsString(env, msg) });
}

fn jsUndefined(env: napi_env) napi_value {
    var r: napi_value = null;
    _ = napi_get_undefined(env, &r);
    return r;
}

fn jsNoMemory(env: napi_env) napi_value {
    return jsRaise(env, "RangeError", "zig-anything: out of memory");
}

fn jsBatchOk(comptime f: anytype, comptime pi: usize) bool {
    return jsNative(f) and batchOk(f, pi);
}

/// A typed array of n elements of `kind` (bytes `size` each) and its memory.
fn jsTyped(env: napi_env, kind: c_int, comptime T: type, n: usize) ?struct { napi_value, []T } {
    var data: ?*anyopaque = null;
    var ab: napi_value = null;
    if (napi_create_arraybuffer(env, @sizeOf(T) * n, &data, &ab) != 0) return null;
    var ta: napi_value = null;
    if (napi_create_typedarray(env, kind, n, ab, 0, &ta) != 0) return null;
    const p: [*]T = if (n == 0) undefined else @ptrCast(@alignCast(data.?));
    return .{ ta, p[0..n] };
}

/// Native batches for the Node-API addon: as PyBatch, with JS values.
/// Results come back as one typed array (no number object per item): a
/// Float64Array for floats and safe integers, a BigInt64Array or
/// BigUint64Array for other integers and a Uint8Array for bools. The
/// wrapper turns it into a plain array for run() and keeps it for
/// runArray().
fn JsBatch(comptime D: type, comptime k: usize, comptime pi: usize) type {
    return struct {
        const C = BatchCore(D, k, pi);
        const R = C.R;

        /// Decodes every item, or returns false (the wasm batch is used).
        fn fill(st: *NativeBatch, env: napi_env, arr: napi_value) PyDecodeError!bool {
            var is_arr = false;
            if (napi_is_array(env, arr, &is_arr) != 0 or !is_arr) return false;
            var n: u32 = 0;
            _ = napi_get_array_length(env, arr, &n);
            const ma = st.mem.allocator();
            const items = try ma.alloc(C.Item, n);
            for (items, 0..) |*x, i| {
                var has = false;
                _ = napi_has_element(env, arr, @intCast(i), &has);
                if (!has) return false;
                var e: napi_value = null;
                _ = napi_get_element(env, arr, @intCast(i), &e);
                x.* = jsDecode(C.Item, env, ma, e) catch |err| switch (err) {
                    error.Unsupported => return false,
                    error.OutOfMemory => return error.OutOfMemory,
                };
            }
            st.items = @ptrCast(items.ptr);
            st.len = n;
            return true;
        }

        /// Items packed by the wrapper (jsPackKind of Item): one
        /// Float64Array of all numbers and, for slices, a Float64Array of
        /// the n + 1 offsets of the items in it. Copied into st.mem.
        fn fillPacked(st: *NativeBatch, env: napi_env, data_v: napi_value, offs_v: napi_value) Allocator.Error!bool {
            const kind = comptime jsPackKind(C.Item);
            if (kind == 0) return false;
            const data = jsF64View(env, data_v) orelse return false;
            const ma = st.mem.allocator();
            if (kind == 1) {
                const items = try ma.dupe(f64, data);
                st.items = @ptrCast(items.ptr);
                st.len = items.len;
                return true;
            }
            const offs = jsF64View(env, offs_v) orelse return false;
            if (offs.len == 0 or offs[0] != 0 or offs[offs.len - 1] != @as(f64, @floatFromInt(data.len))) return false;
            const all = try ma.dupe(f64, data);
            const items = try ma.alloc(C.Item, offs.len - 1);
            for (items, 0..) |*x, i| {
                const lo = offs[i];
                const hi = offs[i + 1];
                if (!(lo <= hi) or hi > @as(f64, @floatFromInt(all.len))) return false;
                x.* = all[@intFromFloat(lo)..@intFromFloat(hi)];
            }
            st.items = @ptrCast(items.ptr);
            st.len = items.len;
            return true;
        }

        /// Returns undefined when an argument needs the wasm batch.
        fn run(st: *NativeBatch, env: napi_env, args: []const napi_value, threads: u32) napi_value {
            if (args.len != C.nparams - 1) return jsUndefined(env);
            st.run_retain.reset(&st.run_mem);
            const ra = st.run_mem.allocator();
            var template: C.Args = undefined;
            inline for (C.info.param_types, 0..) |p, j| {
                if (C.takes_alloc and j == 0) continue;
                if (j == C.first + pi) continue;
                template[j] = jsDecodeArg(p.?, env, ra, args[C.argAt(j)]) catch |e| switch (e) {
                    error.Unsupported => return jsUndefined(env),
                    error.OutOfMemory => return jsNoMemory(env),
                };
            }
            const out = C.exec(st, ra, &template, threads, .off) catch return jsNoMemory(env);
            if (out.failed) |c| return jsRaise(env, c.err_name, c.err_msg[0..c.err_len]);
            const results = out.results;
            const n = results.len;
            switch (@typeInfo(R)) {
                .bool => {
                    const t = jsTyped(env, NAPI_UINT8_ARRAY, u8, n) orelse return null;
                    for (t[1], results) |*d, r| d.* = @intFromBool(r);
                    return t[0];
                },
                .float => {
                    const t = jsTyped(env, NAPI_FLOAT64_ARRAY, f64, n) orelse return null;
                    for (t[1], results) |*d, r| d.* = @floatCast(r);
                    return t[0];
                },
                .int => |info| {
                    const safe = for (results) |r| {
                        if (@as(i128, r) > max_safe_int or @as(i128, r) < -max_safe_int) break false;
                    } else true;
                    if (safe) {
                        const t = jsTyped(env, NAPI_FLOAT64_ARRAY, f64, n) orelse return null;
                        for (t[1], results) |*d, r| d.* = @floatFromInt(r);
                        return t[0];
                    }
                    if (info.signedness == .signed) {
                        const t = jsTyped(env, NAPI_BIGINT64_ARRAY, i64, n) orelse return null;
                        for (t[1], results) |*d, r| d.* = r;
                        return t[0];
                    }
                    const t = jsTyped(env, NAPI_BIGUINT64_ARRAY, u64, n) orelse return null;
                    for (t[1], results) |*d, r| d.* = r;
                    return t[0];
                },
                else => comptime unreachable,
            }
        }
    };
}

fn jsBatchOf(env: napi_env, v: napi_value) ?*NativeBatch {
    var p: ?*anyopaque = null;
    if (napi_get_value_external(env, v, &p) != 0) return null;
    return @ptrCast(@alignCast(p orelse return null));
}

fn jsU32(env: napi_env, v: napi_value) ?u32 {
    var x: u32 = 0;
    return if (napi_get_value_uint32(env, v, &x) == 0) x else null;
}

/// __batchNew(fn index, batched position, items), __batchRun(batch,
/// threads, ...other args) and __batchFree(batch) of the addon.
fn JsBatchEntries(comptime D: type) type {
    return struct {
        fn freeMem(st: *NativeBatch) void {
            st.mem.deinit();
            st.run_mem.deinit();
            st.mem = .init(allocator);
            st.run_mem = .init(allocator);
            st.len = 0;
        }

        fn finalize(_: napi_env, data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const st: *NativeBatch = @ptrCast(@alignCast(data orelse return));
            st.mem.deinit();
            st.run_mem.deinit();
            allocator.destroy(st);
        }

        /// A native batch (an external value), or undefined when the
        /// function or an item needs the wasm batch.
        /// __batchNew(id, param, items[, data, offsets]): data and offsets
        /// are the items packed (JsBatch.fillPacked).
        fn new(env: napi_env, info: napi_callback_info) callconv(.c) napi_value {
            var argv: [5]napi_value = @splat(null);
            var argc: usize = 5;
            _ = napi_get_cb_info(env, info, &argc, &argv, null, null);
            if (argc < 3) return jsUndefined(env);
            const id = jsU32(env, argv[0]) orelse return jsUndefined(env);
            const param = jsU32(env, argv[1]) orelse return jsUndefined(env);
            inline for (D.functions, 0..) |n, k| {
                if (comptime isFnDecl(D.PortType, n)) if (k == id) {
                    const f = @field(D.PortType, n);
                    const np = @typeInfo(@TypeOf(f)).@"fn".param_types.len;
                    inline for (0..np) |pi| {
                        if (comptime jsBatchOk(f, pi)) if (pi == param) {
                            const st = allocator.create(NativeBatch) catch return jsNoMemory(env);
                            st.* = .{ .fn_id = id, .param = param, .mem = .init(allocator), .run_mem = .init(allocator), .items = undefined, .len = 0 };
                            const JB = JsBatch(D, k, pi);
                            const ok = if (argc >= 5) JB.fillPacked(st, env, argv[3], argv[4]) catch false else JB.fill(st, env, argv[2]) catch false;
                            var ext: napi_value = null;
                            if (!ok or napi_create_external(env, st, &finalize, null, &ext) != 0) {
                                finalize(env, st, null);
                                return jsUndefined(env);
                            }
                            return ext;
                        };
                    }
                };
            }
            return jsUndefined(env);
        }

        fn run(env: napi_env, info: napi_callback_info) callconv(.c) napi_value {
            var argv: [18]napi_value = @splat(null);
            var argc: usize = argv.len;
            _ = napi_get_cb_info(env, info, &argc, &argv, null, null);
            if (argc < 2 or argc > argv.len) return jsUndefined(env);
            const st = jsBatchOf(env, argv[0]) orelse return jsUndefined(env);
            const threads = jsU32(env, argv[1]) orelse 0;
            const args = argv[2..argc];
            inline for (D.functions, 0..) |n, k| {
                if (comptime isFnDecl(D.PortType, n)) if (k == st.fn_id) {
                    const f = @field(D.PortType, n);
                    const np = @typeInfo(@TypeOf(f)).@"fn".param_types.len;
                    inline for (0..np) |pi| {
                        if (comptime jsBatchOk(f, pi)) if (pi == st.param) return JsBatch(D, k, pi).run(st, env, args, threads);
                    }
                };
            }
            return jsUndefined(env);
        }

        /// Frees the items and run memory now; the external keeps the
        /// (empty) batch until it is collected.
        fn free(env: napi_env, info: napi_callback_info) callconv(.c) napi_value {
            var argv: [1]napi_value = @splat(null);
            var argc: usize = 1;
            _ = napi_get_cb_info(env, info, &argc, &argv, null, null);
            if (jsBatchOf(env, argv[0])) |st| freeMem(st);
            return jsUndefined(env);
        }
    };
}

/// For src/napi.zig of JS units: `napi_register_module_v1` exports `init`.
/// init(jsonPath, raise, decode) keeps the wrapper's functions and returns
/// an object with a native function per port function that converts its
/// arguments exactly (the others are left out: the wrapper keeps the JSON
/// path for them), `__pin(on)` and the native batch functions
/// (JsBatchEntries).
pub fn exportNapi(comptime D: type) void {
    const S = struct {
        fn init(env: napi_env, info: napi_callback_info) callconv(.c) napi_value {
            var argv: [5]napi_value = @splat(null);
            var argc: usize = 5;
            _ = napi_get_cb_info(env, info, &argc, &argv, null, null);
            if (argc < 3) return null;
            var old: ?*anyopaque = null;
            _ = napi_get_instance_data(env, &old);
            const h: *JsHost = if (old) |o| @ptrCast(@alignCast(o)) else blk: {
                const n = allocator.create(JsHost) catch return null;
                n.* = .{};
                if (napi_set_instance_data(env, n, &freeHost, null) != 0) {
                    allocator.destroy(n);
                    return null;
                }
                break :blk n;
            };
            // A second init (the wrapper loaded again) replaces the functions.
            inline for (.{ &h.json_path, &h.raise, &h.decode, &h.encode, &h.result }) |r| if (r.*) |x| {
                _ = napi_delete_reference(env, x);
                r.* = null;
            };
            _ = napi_create_reference(env, argv[0], 1, &h.json_path);
            _ = napi_create_reference(env, argv[1], 1, &h.raise);
            _ = napi_create_reference(env, argv[2], 1, &h.decode);
            if (argc >= 5) {
                _ = napi_create_reference(env, argv[3], 1, &h.encode);
                _ = napi_create_reference(env, argv[4], 1, &h.result);
            }
            var obj: napi_value = null;
            _ = napi_create_object(env, &obj);
            // __classes: {Class: {new(target, ...args), methods: {name: fn}}}.
            // Objects live in the addon, tied to their JS object (napi_wrap).
            if (argc >= 5) {
                var classes: napi_value = null;
                _ = napi_create_object(env, &classes);
                inline for (D.functions, 0..) |n, k| {
                    if (comptime !isFnDecl(D.PortType, n)) {
                        const T = ClassOf(D, k);
                        const E = JsObjEntries(D, k);
                        var c: napi_value = null;
                        _ = napi_create_object(env, &c);
                        var nf: napi_value = null;
                        _ = napi_create_function(env, "new", 3, &E.new, null, &nf);
                        _ = napi_set_named_property(env, c, "new", nf);
                        var ms: napi_value = null;
                        _ = napi_create_object(env, &ms);
                        inline for (@typeInfo(T).@"struct".decl_names) |dn| {
                            if (comptime isMethod(T, @field(T, dn))) {
                                var mf: napi_value = null;
                                _ = napi_create_function(env, dn.ptr, dn.len, &JsMethodEntry(D, k, dn).call, null, &mf);
                                const dz: [:0]const u8 = (dn ++ "\x00")[0..dn.len :0];
                                _ = napi_set_named_property(env, ms, dz.ptr, mf);
                            }
                        }
                        _ = napi_set_named_property(env, c, "methods", ms);
                        const nz: [:0]const u8 = (n ++ "\x00")[0..n.len :0];
                        _ = napi_set_named_property(env, classes, nz.ptr, c);
                    }
                }
                _ = napi_set_named_property(env, obj, "__classes", classes);
            }
            inline for (D.functions, 0..) |n, k| {
                if (comptime isFnDecl(D.PortType, n) and jsNative(@field(D.PortType, n))) {
                    var fv: napi_value = null;
                    _ = napi_create_function(env, n.ptr, n.len, &NapiEntry(D, k).call, null, &fv);
                    const nz: [:0]const u8 = (n ++ "\x00")[0..n.len :0];
                    _ = napi_set_named_property(env, obj, nz.ptr, fv);
                }
            }
            var pin: napi_value = null;
            _ = napi_create_function(env, "__pin", 5, &pinFn, null, &pin);
            _ = napi_set_named_property(env, obj, "__pin", pin);
            // __pack: {function: [jsPackKind of each parameter]} for the
            // native functions with a packed parameter.
            var pack: napi_value = null;
            _ = napi_create_object(env, &pack);
            inline for (D.functions) |n| {
                if (comptime isFnDecl(D.PortType, n) and jsNative(@field(D.PortType, n))) {
                    const pinfo = @typeInfo(@TypeOf(@field(D.PortType, n))).@"fn";
                    const pfirst = if (pinfo.param_types.len > 0 and pinfo.param_types[0].? == Allocator) 1 else 0;
                    const kinds = comptime blk: {
                        var ks: [pinfo.param_types.len - pfirst]u8 = undefined;
                        for (&ks, pinfo.param_types[pfirst..]) |*kk, p| kk.* = jsPackKind(p.?);
                        break :blk ks;
                    };
                    if (comptime std.mem.indexOfAny(u8, &kinds, &.{ 1, 2 }) != null) {
                        var arr: napi_value = null;
                        _ = napi_create_array_with_length(env, kinds.len, &arr);
                        for (kinds, 0..) |kk, i| _ = napi_set_element(env, arr, @intCast(i), jsBuild(env, @as(f64, @floatFromInt(kk))));
                        const nz: [:0]const u8 = (n ++ "\x00")[0..n.len :0];
                        _ = napi_set_named_property(env, pack, nz.ptr, arr);
                    }
                }
            }
            _ = napi_set_named_property(env, obj, "__pack", pack);
            const B = JsBatchEntries(D);
            inline for (.{ .{ "__batchNew", &B.new }, .{ "__batchRun", &B.run }, .{ "__batchFree", &B.free } }) |e| {
                var fv: napi_value = null;
                _ = napi_create_function(env, e[0], e[0].len, e[1], null, &fv);
                _ = napi_set_named_property(env, obj, e[0], fv);
            }
            return obj;
        }
        fn freeHost(_: napi_env, data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const h: *JsHost = @ptrCast(@alignCast(data orelse return));
            allocator.destroy(h);
        }
        fn pinFn(env: napi_env, info: napi_callback_info) callconv(.c) napi_value {
            var argv: [1]napi_value = @splat(null);
            var argc: usize = 1;
            _ = napi_get_cb_info(env, info, &argc, &argv, null, null);
            var on = false;
            _ = napi_get_value_bool(env, argv[0], &on);
            pinExport(@intFromBool(on));
            return null;
        }
        fn register(env: napi_env, exports: napi_value) callconv(.c) napi_value {
            var fv: napi_value = null;
            _ = napi_create_function(env, "init", 4, &init, null, &fv);
            _ = napi_set_named_property(env, exports, "init", fv);
            return exports;
        }
    };
    @export(&S.register, .{ .name = "napi_register_module_v1" });
}

// ------------------------------------------------------------ CPython entry points

/// A CPython object. zart reads only its type pointer (at py.type_offset).
const PyObject = opaque {};

/// CPython C-API functions and objects. The Python wrapper fills this table
/// with ctypes.pythonapi addresses (za_py_init), so the library does not
/// link against libpython and still loads in any host.
const PyApi = extern struct {
    long_as_ll: *const fn (*PyObject, *c_int) callconv(.c) c_longlong,
    long_from_ll: *const fn (c_longlong) callconv(.c) ?*PyObject,
    long_from_ull: *const fn (c_ulonglong) callconv(.c) ?*PyObject,
    float_as_double: *const fn (*PyObject) callconv(.c) f64,
    float_from_double: *const fn (f64) callconv(.c) ?*PyObject,
    unicode_as_utf8: *const fn (*PyObject, *isize) callconv(.c) ?[*]const u8,
    unicode_from: *const fn ([*]const u8, isize) callconv(.c) ?*PyObject,
    bytes_as: *const fn (*PyObject, *[*]u8, *isize) callconv(.c) c_int,
    bytes_from: *const fn ([*]const u8, isize) callconv(.c) ?*PyObject,
    list_size: *const fn (*PyObject) callconv(.c) isize,
    list_get: *const fn (*PyObject, isize) callconv(.c) ?*PyObject,
    list_new: *const fn (isize) callconv(.c) ?*PyObject,
    list_set: *const fn (*PyObject, isize, *PyObject) callconv(.c) c_int,
    tuple_size: *const fn (*PyObject) callconv(.c) isize,
    tuple_get: *const fn (*PyObject, isize) callconv(.c) ?*PyObject,
    tuple_new: *const fn (isize) callconv(.c) ?*PyObject,
    tuple_set: *const fn (*PyObject, isize, *PyObject) callconv(.c) c_int,
    dict_new: *const fn () callconv(.c) ?*PyObject,
    dict_set_str: *const fn (*PyObject, [*:0]const u8, *PyObject) callconv(.c) c_int,
    err_clear: *const fn () callconv(.c) void,
    err_no_memory: *const fn () callconv(.c) ?*PyObject,
    incref: *const fn (*PyObject) callconv(.c) void,
    decref: *const fn (*PyObject) callconv(.c) void,
    vectorcall: *const fn (*PyObject, [*]const *PyObject, usize, ?*PyObject) callconv(.c) ?*PyObject,
    cmethod_new: *const fn (*PyMethodDef, ?*PyObject, ?*PyObject, ?*PyObject) callconv(.c) ?*PyObject,
    save_thread: *const fn () callconv(.c) ?*anyopaque,
    restore_thread: *const fn (?*anyopaque) callconv(.c) void,
    descr_new_method: *const fn (*PyObject, *PyMethodDef) callconv(.c) ?*PyObject,
    t_int: *PyObject,
    t_float: *PyObject,
    t_str: *PyObject,
    t_bytes: *PyObject,
    t_list: *PyObject,
    t_tuple: *PyObject,
    none: *PyObject,
    true_: *PyObject,
    false_: *PyObject,
    type_offset: usize,
};

const PyMethodDef = extern struct {
    name: [*:0]const u8,
    meth: *const anyopaque,
    flags: c_int,
    doc: ?[*:0]const u8,
};

const METH_FASTCALL: c_int = 0x0080;
const METH_KEYWORDS: c_int = 0x0002;

var py: PyApi = undefined;
var py_ready = false;

fn pyType(o: *PyObject) *PyObject {
    return @as(*const *PyObject, @ptrFromInt(@intFromPtr(o) + py.type_offset)).*;
}

/// Argument types the native entry decodes itself. Others make the whole
/// function use the JSON path.
fn pyArgOk(comptime T: type) bool {
    if (T == Bytes) return true;
    if (T == Value or hasHook(T, "zartDecode")) return false;
    return switch (@typeInfo(T)) {
        .bool, .int, .float => true,
        .optional => |o| pyArgOk(o.child),
        .pointer => |p| p.size == .slice and (p.child == u8 or pyArgOk(p.child)),
        else => false,
    };
}

/// Result types the native entry builds itself.
fn pyRetOk(comptime T: type) bool {
    if (T == Bytes) return true;
    if (T == Value or hasHook(T, "zartEncode")) return false;
    return switch (@typeInfo(T)) {
        .void, .bool, .float => true,
        .int => |i| i.bits <= 64,
        .optional => |o| pyRetOk(o.child),
        .pointer => |p| p.size == .slice and (p.child == u8 or pyRetOk(p.child)),
        .@"struct" => |st| blk: {
            for (st.field_types) |ft| if (!pyRetOk(ft)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

fn pyNative(comptime f: anytype) bool {
    const info = @typeInfo(@TypeOf(f)).@"fn";
    const first = if (info.param_types.len > 0 and info.param_types[0].? == Allocator) 1 else 0;
    for (info.param_types[first..]) |p| if (!pyArgOk(p.?)) return false;
    const R = info.return_type.?;
    return pyRetOk(if (@typeInfo(R) == .error_union) @typeInfo(R).error_union.payload else R);
}

const PyDecodeError = error{ Unsupported, OutOfMemory };

/// Decodes a Python object exactly as the JSON path would, or returns
/// Unsupported for anything else (then the JSON path handles the call).
/// Text and bytes are borrowed views of the object's own buffer: valid
/// while the call runs, with no copy.
fn pyDecode(comptime T: type, arena: Allocator, o: *PyObject) PyDecodeError!T {
    if (T == Bytes) {
        if (pyType(o) != py.t_bytes) return error.Unsupported;
        var ptr: [*]u8 = undefined;
        var len: isize = 0;
        if (py.bytes_as(o, &ptr, &len) != 0) {
            py.err_clear();
            return error.Unsupported;
        }
        return .{ .data = ptr[0..@intCast(len)] };
    }
    switch (@typeInfo(T)) {
        .bool => return if (o == py.true_) true else if (o == py.false_) false else error.Unsupported,
        .int => {
            if (pyType(o) != py.t_int) return error.Unsupported;
            var ovf: c_int = 0;
            const v = py.long_as_ll(o, &ovf);
            if (ovf != 0) return error.Unsupported;
            return std.math.cast(T, v) orelse error.Unsupported;
        },
        .float => {
            const t = pyType(o);
            if (t == py.t_float) return @floatCast(py.float_as_double(o));
            if (t != py.t_int) return error.Unsupported;
            var ovf: c_int = 0;
            const v = py.long_as_ll(o, &ovf);
            if (ovf != 0) return error.Unsupported;
            return @floatFromInt(v);
        },
        .optional => |opt| return if (o == py.none) null else try pyDecode(opt.child, arena, o),
        .pointer => |p| {
            const t = pyType(o);
            if (p.child == u8) {
                if (t != py.t_str) return error.Unsupported;
                var len: isize = 0;
                const ptr = py.unicode_as_utf8(o, &len) orelse {
                    py.err_clear(); // lone surrogates: the JSON path decides
                    return error.Unsupported;
                };
                return ptr[0..@intCast(len)];
            }
            const is_list = t == py.t_list;
            if (!is_list and t != py.t_tuple) return error.Unsupported;
            const n: usize = @intCast(if (is_list) py.list_size(o) else py.tuple_size(o));
            const out = try arena.alloc(p.child, n);
            for (out, 0..) |*x, i| {
                const item = (if (is_list) py.list_get(o, @intCast(i)) else py.tuple_get(o, @intCast(i))) orelse return error.Unsupported;
                x.* = try pyDecode(p.child, arena, item);
            }
            return out;
        },
        else => comptime unreachable,
    }
}

fn pyNone() *PyObject {
    py.incref(py.none);
    return py.none;
}

/// Builds the Python object the JSON path would give the caller. Null when
/// CPython ran out of memory (its exception is set).
fn pyEncode(value: anytype) ?*PyObject {
    const T = @TypeOf(value);
    if (T == Bytes) return py.bytes_from(value.data.ptr, @intCast(value.data.len));
    switch (@typeInfo(T)) {
        .void => return pyNone(),
        .bool => {
            const o = if (value) py.true_ else py.false_;
            py.incref(o);
            return o;
        },
        .int => |i| return if (i.signedness == .signed or i.bits < 64) py.long_from_ll(@intCast(value)) else py.long_from_ull(value),
        .float => return py.float_from_double(@floatCast(value)),
        .optional => return if (value) |v| pyEncode(v) else pyNone(),
        .pointer => |p| {
            if (p.child == u8) {
                // Not UTF-8: bytes, as writeString's $bytes would give.
                if (!std.unicode.utf8ValidateSlice(value)) return py.bytes_from(value.ptr, @intCast(value.len));
                return py.unicode_from(value.ptr, @intCast(value.len));
            }
            const list = py.list_new(@intCast(value.len)) orelse return null;
            for (value, 0..) |x, i| {
                const item = pyEncode(x) orelse {
                    py.decref(list);
                    return null;
                };
                _ = py.list_set(list, @intCast(i), item); // steals item
            }
            return list;
        },
        .@"struct" => |st| {
            if (st.is_tuple) {
                const tup = py.tuple_new(st.field_names.len) orelse return null;
                inline for (st.field_names, 0..) |name, i| {
                    const item = pyEncode(@field(value, name)) orelse {
                        py.decref(tup);
                        return null;
                    };
                    _ = py.tuple_set(tup, i, item);
                }
                return tup;
            }
            const d = py.dict_new() orelse return null;
            inline for (st.field_names) |name| {
                const item = pyEncode(@field(value, name)) orelse {
                    py.decref(d);
                    return null;
                };
                const rc = py.dict_set_str(d, name, item);
                py.decref(item);
                if (rc != 0) {
                    py.decref(d);
                    return null;
                }
            }
            return d;
        },
        else => comptime unreachable,
    }
}

/// `self` of every native function: a tuple (json_path, raise_error,
/// binder) from the wrapper.
fn pyFallback(self: *PyObject, args: [*]const *PyObject, nargs: isize) ?*PyObject {
    const json_path = py.tuple_get(self, 0) orelse return null;
    return py.vectorcall(json_path, args, @intCast(nargs), null);
}

/// A call with keywords or another argument count: the wrapper's binder
/// fills it in as the original would, then calls back with every argument.
fn pyBind(self: *PyObject, args: [*]const *PyObject, nargs: isize, kwnames: ?*PyObject) ?*PyObject {
    const binder = py.tuple_get(self, 2) orelse return null;
    return py.vectorcall(binder, args, @intCast(nargs), kwnames);
}

fn pyRaise(self: *PyObject, name: []const u8, msg: []const u8) ?*PyObject {
    const raiser = py.tuple_get(self, 1) orelse return null;
    const n = py.unicode_from(name.ptr, @intCast(name.len)) orelse return null;
    defer py.decref(n);
    const m = (if (std.unicode.utf8ValidateSlice(msg)) py.unicode_from(msg.ptr, @intCast(msg.len)) else py.bytes_from(msg.ptr, @intCast(msg.len))) orelse return null;
    defer py.decref(m);
    const argv = [_]*PyObject{ n, m };
    const r = py.vectorcall(raiser, &argv, 2, null) orelse return null;
    py.decref(r); // raise_error always raises; a return is a bug in it
    return null;
}

/// The METH_FASTCALL entry point of function `k` of D.
fn PyEntry(comptime D: type, comptime k: usize) type {
    return struct {
        const f = @field(D.PortType, D.functions[k]);
        const name_z: [:0]const u8 = (D.functions[k] ++ "\x00")[0..D.functions[k].len :0];
        var def: PyMethodDef = .{ .name = name_z.ptr, .meth = @ptrCast(&call), .flags = METH_FASTCALL | METH_KEYWORDS, .doc = null };

        fn call(self: ?*PyObject, args: [*]const *PyObject, nargs: isize, kwnames: ?*PyObject) callconv(.c) ?*PyObject {
            const me = self orelse return null;
            const info = @typeInfo(@TypeOf(f)).@"fn";
            const takes_alloc = info.param_types.len > 0 and info.param_types[0].? == Allocator;
            const first = if (takes_alloc) 1 else 0;
            if (kwnames != null or nargs != info.param_types.len - first) return pyBind(me, args, nargs, kwnames);
            const s = scratchState();
            s.reset();
            const arena = s.arena.allocator();
            var call_args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
            inline for (info.param_types, 0..) |p, i| {
                if (takes_alloc and i == 0) {
                    call_args[0] = arena;
                } else {
                    call_args[i] = pyDecode(p.?, arena, args[i - first]) catch |e| switch (e) {
                        error.Unsupported => return pyFallback(me, args, nargs),
                        error.OutOfMemory => return py.err_no_memory(),
                    };
                }
            }
            _ = statAdd(&stats.calls, 1);
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            msg_len = 0;
            const R = info.return_type.?;
            const result = if (@typeInfo(R) == .error_union)
                @call(.auto, f, call_args) catch |err| return pyRaise(me, @errorName(err), msg_buf[0..msg_len])
            else
                @call(.auto, f, call_args);
            return pyEncode(result);
        }
    };
}

// ---- objects of ported classes

/// Offset of the `_h` slot (the handle, a Python int) in the wrapper's
/// class proxy instances; 0 until za_py_obj_init.
var py_slot: usize = 0;

/// The object box behind proxy instance `o`, or null when its slot holds
/// no live handle (never set, or freed).
fn pyBox(o: *PyObject) ?*ObjBox {
    if (py_slot == 0) return null;
    const v = @as(*const ?*PyObject, @ptrFromInt(@intFromPtr(o) + py_slot)).* orelse return null;
    if (pyType(v) != py.t_int) return null;
    var ovf: c_int = 0;
    const h = py.long_as_ll(v, &ovf);
    if (ovf != 0 or h <= 0) return null;
    return @ptrFromInt(@as(usize, @intCast(h)));
}

/// A call the native entry does not take: ctx[0] (the JSON-path method)
/// gets it with `me` first, keywords and all, and answers as before.
fn pyFallbackSelf(ctx: *PyObject, me: *PyObject, args: [*]const *PyObject, nargs: isize, kwnames: ?*PyObject) ?*PyObject {
    const json_path = py.tuple_get(ctx, 0) orelse return null;
    const nkw: usize = if (kwnames) |kn| @intCast(py.tuple_size(kn)) else 0;
    const total = @as(usize, @intCast(nargs)) + nkw;
    var buf: [33]*PyObject = undefined;
    const all = if (total + 1 <= buf.len) buf[0 .. total + 1] else allocator.alloc(*PyObject, total + 1) catch return py.err_no_memory();
    defer if (all.ptr != &buf) allocator.free(all);
    all[0] = me;
    @memcpy(all[1..], args[0..total]);
    return py.vectorcall(json_path, all.ptr, @as(usize, @intCast(nargs)) + 1, kwnames);
}

/// Same as pyFallback, with keywords passed on.
fn pyFallbackKw(ctx: *PyObject, args: [*]const *PyObject, nargs: isize, kwnames: ?*PyObject) ?*PyObject {
    const json_path = py.tuple_get(ctx, 0) orelse return null;
    return py.vectorcall(json_path, args, @intCast(nargs), kwnames);
}

/// The native constructor of class `k`: init's arguments in, the handle
/// (a Python int) out. `self` is (JSON-path constructor, raise_error).
fn PyNewEntry(comptime D: type, comptime k: usize) type {
    return struct {
        const T = ClassOf(D, k);
        const f = T.init;
        var def: PyMethodDef = .{ .name = "__za_new", .meth = @ptrCast(&call), .flags = METH_FASTCALL | METH_KEYWORDS, .doc = null };

        fn call(self: ?*PyObject, args: [*]const *PyObject, nargs: isize, kwnames: ?*PyObject) callconv(.c) ?*PyObject {
            const me = self orelse return null;
            const info = @typeInfo(@TypeOf(f)).@"fn";
            const first = comptime firstArg(f, 0);
            if (kwnames != null or nargs != info.param_types.len - first) return pyFallbackKw(me, args, nargs, kwnames);
            const s = scratchState();
            s.reset();
            const arena = s.arena.allocator();
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            const box = newBox(T, k) catch return py.err_no_memory();
            var call_args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
            inline for (info.param_types, 0..) |p, i| {
                if (i < first) {
                    call_args[i] = box.arena.allocator();
                } else {
                    call_args[i] = pyDecode(p.?, arena, args[i - first]) catch |e| {
                        dropBox(box);
                        return switch (e) {
                            error.Unsupported => pyFallbackKw(me, args, nargs, null),
                            error.OutOfMemory => py.err_no_memory(),
                        };
                    };
                }
            }
            msg_len = 0;
            const ptr: *T = @ptrCast(@alignCast(box.ptr));
            const R = info.return_type.?;
            ptr.* = if (@typeInfo(R) == .error_union)
                @call(.auto, f, call_args) catch |err| {
                    dropBox(box);
                    return pyRaise(me, @errorName(err), msg_buf[0..msg_len]);
                }
            else
                @call(.auto, f, call_args);
            _ = statAdd(&stats.calls, 1);
            return py.long_from_ll(@intCast(@intFromPtr(box)));
        }
    };
}

/// Method `dn` of class `k` as a method descriptor of the proxy class:
/// CPython passes the instance as `self`, and the handle comes from its
/// slot. `ctx` is (JSON-path method, raise_error).
fn PyMethodEntry(comptime D: type, comptime k: usize, comptime dn: []const u8) type {
    return struct {
        const T = ClassOf(D, k);
        const m = @field(T, dn);
        const name_z: [:0]const u8 = (dn ++ "\x00")[0..dn.len :0];
        var def: PyMethodDef = .{ .name = name_z.ptr, .meth = @ptrCast(&call), .flags = METH_FASTCALL | METH_KEYWORDS, .doc = null };
        var ctx: ?*PyObject = null;

        fn call(self: ?*PyObject, args: [*]const *PyObject, nargs: isize, kwnames: ?*PyObject) callconv(.c) ?*PyObject {
            const me = self orelse return null;
            const c = ctx orelse return null;
            const info = @typeInfo(@TypeOf(m)).@"fn";
            const first = comptime firstArg(m, 1);
            if (kwnames != null or nargs != info.param_types.len - first) return pyFallbackSelf(c, me, args, nargs, kwnames);
            const box = pyBox(me) orelse return pyFallbackSelf(c, me, args, nargs, null);
            if (box.class_id != k) return pyFallbackSelf(c, me, args, nargs, null);
            const s = scratchState();
            s.reset();
            const arena = s.arena.allocator();
            var call_args: std.meta.ArgsTuple(@TypeOf(m)) = undefined;
            call_args[0] = @ptrCast(@alignCast(box.ptr));
            inline for (info.param_types[1..], 1..) |p, i| {
                if (i < first) {
                    call_args[i] = arena;
                } else {
                    call_args[i] = pyDecode(p.?, arena, args[i - first]) catch |e| switch (e) {
                        error.Unsupported => return pyFallbackSelf(c, me, args, nargs, null),
                        error.OutOfMemory => return py.err_no_memory(),
                    };
                }
            }
            _ = statAdd(&stats.calls, 1);
            if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
            msg_len = 0;
            const R = info.return_type.?;
            const result = if (@typeInfo(R) == .error_union)
                @call(.auto, m, call_args) catch |err| return pyRaise(c, @errorName(err), msg_buf[0..msg_len])
            else
                @call(.auto, m, call_args);
            return pyEncode(result);
        }
    };
}

/// __del__ of the proxy classes: frees the object and sets the slot to 0,
/// so a second call (an explicit __del__, then the collector's) does nothing.
const PyFreeEntry = struct {
    var def: PyMethodDef = .{ .name = "__del__", .meth = @ptrCast(&call), .flags = METH_FASTCALL | METH_KEYWORDS, .doc = null };

    fn call(self: ?*PyObject, _: [*]const *PyObject, _: isize, _: ?*PyObject) callconv(.c) ?*PyObject {
        const me = self orelse return null;
        if (pyBox(me)) |box| {
            const zero = py.long_from_ll(0) orelse return null;
            const sp: *?*PyObject = @ptrFromInt(@intFromPtr(me) + py_slot);
            const old = sp.*;
            sp.* = zero;
            if (old) |o| py.decref(o);
            box.free(box);
        }
        return pyNone();
    }
};

/// True when method `dn` of T takes the native path: Python arguments and
/// result it converts itself.
fn pyMethodNative(comptime T: type, comptime dn: []const u8) bool {
    const m = @field(T, dn);
    return isMethod(T, m) and argsOk(m, 1, pyArgOk) and retOk(m, pyRetOk);
}

/// Native batch: items decoded once into the batched parameter's Zig type
/// (text borrowed from the item objects, which the wrapper keeps alive).
const NativeBatch = struct {
    fn_id: u32,
    param: u32,
    mem: std.heap.ArenaAllocator,
    run_mem: std.heap.ArenaAllocator,
    run_retain: Retain = .{},
    est: Estimate = .{},
    items: *const anyopaque,
    len: usize,
};

/// No mutable slice anywhere in T: decoded values can be shared by calls.
fn constSlices(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |o| constSlices(o.child),
        .pointer => |p| p.attrs.@"const" and constSlices(p.child),
        else => true,
    };
}

fn Payload(comptime f: anytype) type {
    const R = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    return if (@typeInfo(R) == .error_union) @typeInfo(R).error_union.payload else R;
}

/// A native batch over argument `pi` of `f`: native arguments, no mutable
/// slices (items and other arguments are shared by the calls), and a bool
/// or number result (kept without memory between the calls).
fn pyBatchOk(comptime f: anytype, comptime pi: usize) bool {
    return pyNative(f) and batchOk(f, pi);
}

/// The part of pyBatchOk and jsBatchOk that does not depend on the host.
fn batchOk(comptime f: anytype, comptime pi: usize) bool {
    const info = @typeInfo(@TypeOf(f)).@"fn";
    const first = if (info.param_types.len > 0 and info.param_types[0].? == Allocator) 1 else 0;
    if (pi >= info.param_types.len - first) return false;
    for (info.param_types[first..]) |p| if (!constSlices(p.?)) return false;
    return switch (@typeInfo(Payload(f))) {
        .bool, .float => true,
        .int => |i| i.bits <= 64,
        else => false,
    };
}

/// The `threads` bit of a native batch call that asks for number results
/// as bytes: 'q' (i64), 'Q' (u64) or 'd' (f64) and the native-endian values.
const py_batch_buffer: c_longlong = 1 << 32;

/// Bits 33 and 34 of `threads`: always or never release the GIL
/// (release_gil=True/False); neither is auto.
const py_batch_gil_on: c_longlong = 1 << 33;
const py_batch_gil_off: c_longlong = 1 << 34;

/// Estimated wall time from which a native batch releases the GIL by
/// default. Taking it back waits up to one switch interval (5 ms) when
/// another Python thread is busy: 20 runs of 1.5 ms took 140 ms instead of
/// 30 ms when they released it, so a shorter run keeps it.
const gil_release_ns = 5 * std.time.ns_per_ms;

const GilMode = enum { auto, on, off };

/// The array typecode of number results of type R, or 0.
fn bufferCode(comptime R: type) u8 {
    return switch (@typeInfo(R)) {
        .int => |i| if (i.bits <= 64 and (i.signedness == .signed or i.bits < 64)) 'q' else if (i.bits == 64) 'Q' else 0,
        .float => |fl| if (fl.bits <= 64) 'd' else 0,
        else => 0,
    };
}

/// The run of a native batch over argument `pi` of function k, shared by
/// the Python and Node-API entry points. Items and the other arguments are
/// decoded before it starts, so the run touches no host object.
fn BatchCore(comptime D: type, comptime k: usize, comptime pi: usize) type {
    return struct {
        const f = @field(D.PortType, D.functions[k]);
        const info = @typeInfo(@TypeOf(f)).@"fn";
        const takes_alloc = info.param_types.len > 0 and info.param_types[0].? == Allocator;
        const first = if (takes_alloc) 1 else 0;
        const nparams = info.param_types.len - first;
        const Item = info.param_types[first + pi].?;
        const R = Payload(f);
        const Args = std.meta.ArgsTuple(@TypeOf(f));

        /// Parameter j of f (j >= first, j != first + pi) is argument
        /// `argAt(j)` of a run: the arguments around the batched one.
        fn argAt(comptime j: usize) usize {
            return if (j - first < pi) j - first else j - first - 1;
        }

        const Chunk2 = struct {
            q: *Queue,
            template: *const Args,
            items: []const Item,
            results: []R,
            calls: u64 = 0,
            err_index: usize = no_error,
            err_name: []const u8 = &.{},
            err_msg: [1024]u8 = undefined,
            err_len: usize = 0,
        };

        fn runRange(c: *Chunk2, lo: usize, hi: usize) void {
            var call_args = c.template.*;
            // Locals, not c's fields: the loop stays in registers.
            const q = c.q;
            const items = c.items;
            const results = c.results;
            var i = lo;
            defer c.calls += i - lo;
            while (i < hi) : (i += 1) {
                if (i > q.stopAt()) return;
                // Only a function that takes the allocator uses the arena.
                if (takes_alloc) {
                    const s = scratchState();
                    s.reset();
                    call_args[0] = s.arena.allocator();
                }
                call_args[first + pi] = items[i];
                if (isPinned()) pinned_rng = Mt19937.pythonSeed0();
                msg_len = 0;
                if (@typeInfo(info.return_type.?) == .error_union) {
                    results[i] = @call(.auto, f, call_args) catch |err| {
                        c.err_index = i;
                        c.err_name = @errorName(err);
                        c.err_len = msg_len;
                        @memcpy(c.err_msg[0..msg_len], msg_buf[0..msg_len]);
                        q.fail(i);
                        i += 1; // counted
                        return;
                    };
                } else results[i] = @call(.auto, f, call_args);
            }
        }

        fn runAll(c: *Chunk2) void {
            while (c.q.claim()) |r| runRange(c, r[0], r[1]);
        }

        fn worker(c: *Chunk2) void {
            runAll(c);
            if (scratch) |*sc| {
                sc.arena.deinit();
                scratch = null;
            }
        }

        const Outcome = struct {
            results: []R,
            /// The chunk with the lowest failing item, or null.
            failed: ?*const Chunk2,
        };

        /// Runs f over st's items with `template` around them, in st.run_mem
        /// (`ra`). `gil` is for Python hosts (others pass .off): whether the
        /// run releases the GIL.
        fn exec(st: *NativeBatch, ra: Allocator, template: *const Args, threads: u32, gil: GilMode) Allocator.Error!Outcome {
            const items = @as([*]const Item, @ptrCast(@alignCast(st.items)))[0..st.len];
            const n = items.len;
            const results = try ra.alloc(R, n);
            var want: usize = if (threads == 0) (if (can_thread) std.Thread.getCpuCount() catch 1 else 1) else threads;
            if (!can_thread) want = 1;
            want = @min(want, pool.max_threads + 1);
            const probe = if (threads == 0 and want > 1 and st.est.ns == 0) @min(n, batch_probe) else 0;
            var workers = @max(1, @min(want, (n - probe) / Queue.min_chunk));
            if (threads == 0 and st.est.ns != 0) workers = @min(workers, st.est.workers(n, want));
            var q: Queue = .init(probe, n);
            const chunks = try ra.alloc(Chunk2, workers);
            for (chunks) |*c| c.* = .{ .q = &q, .template = template, .items = items, .results = results };
            if (probe > 0) {
                const t0 = monoNs();
                runRange(&chunks[0], 0, probe);
                st.est.add(monoNs() -| t0, chunks[0].calls);
                if (st.est.ns != 0) workers = @min(workers, st.est.workers(n - probe, want));
            }
            q.workers = workers;
            const before = chunks[0].calls;
            const release = switch (gil) {
                .on => true,
                .off => false,
                .auto => st.est.ns != 0 and (n - probe) * st.est.ns / workers >= gil_release_ns,
            };
            const ts = if (release) py.save_thread() else null;
            const ns = runParallel(Chunk2, runAll, worker, chunks, workers);
            if (release) py.restore_thread(ts);
            st.est.add(ns, chunks[0].calls - before);
            var calls: u64 = 0;
            for (chunks) |*c| calls += c.calls;
            _ = statAdd(&stats.calls, calls);
            const first_err = q.stopAt();
            if (first_err != no_error) {
                for (chunks) |*c| if (c.err_index == first_err) return .{ .results = results, .failed = c };
            }
            return .{ .results = results, .failed = null };
        }
    };
}

fn PyBatch(comptime D: type, comptime k: usize, comptime pi: usize) type {
    return struct {
        const C = BatchCore(D, k, pi);
        const R = C.R;

        /// Decodes every item, or returns false (the JSON batch is used).
        fn fill(st: *NativeBatch, list: *PyObject) PyDecodeError!bool {
            if (pyType(list) != py.t_list) return false;
            const n: usize = @intCast(py.list_size(list));
            const ma = st.mem.allocator();
            const items = try ma.alloc(C.Item, n);
            for (items, 0..) |*x, i| {
                x.* = pyDecode(C.Item, ma, py.list_get(list, @intCast(i)).?) catch |e| switch (e) {
                    error.Unsupported => return false,
                    error.OutOfMemory => return error.OutOfMemory,
                };
            }
            st.items = @ptrCast(items.ptr);
            st.len = n;
            return true;
        }

        /// args: the other arguments (as for a call, without the batched one).
        fn run(st: *NativeBatch, self: *PyObject, args: [*]const *PyObject, nargs: isize, threads: u32, buffer: bool, gil_mode: GilMode) ?*PyObject {
            // args[0] is the batch object, for the JSON fallback.
            if (nargs - 1 != C.nparams - 1) return pyFallback(self, args, nargs);
            st.run_retain.reset(&st.run_mem);
            const ra = st.run_mem.allocator();
            var template: C.Args = undefined;
            inline for (C.info.param_types, 0..) |p, j| {
                if (C.takes_alloc and j == 0) continue;
                if (j == C.first + pi) continue;
                template[j] = pyDecode(p.?, ra, args[1 + C.argAt(j)]) catch |e| switch (e) {
                    error.Unsupported => return pyFallback(self, args, nargs),
                    error.OutOfMemory => return py.err_no_memory(),
                };
            }
            // Items and arguments are decoded: the run touches no Python
            // object, so other Python threads may run meanwhile.
            const out = C.exec(st, ra, &template, threads, gil_mode) catch return py.err_no_memory();
            if (out.failed) |c| return pyRaise(self, c.err_name, c.err_msg[0..c.err_len]);
            const results = out.results;
            const n = results.len;
            const code = comptime bufferCode(R);
            if (code != 0 and buffer) {
                // No int or float objects: the wrapper makes an array.array.
                const T = switch (code) {
                    'q' => i64,
                    'Q' => u64,
                    else => f64,
                };
                const bytes = ra.alloc(u8, 1 + 8 * n) catch return py.err_no_memory();
                bytes[0] = code;
                if (R == T) {
                    @memcpy(bytes[1..], std.mem.sliceAsBytes(results));
                } else for (results, 0..) |r, i| {
                    const v: T = if (code == 'd') @floatCast(r) else @intCast(r);
                    @memcpy(bytes[1 + 8 * i ..][0..8], std.mem.asBytes(&v));
                }
                return py.bytes_from(bytes.ptr, @intCast(bytes.len));
            }
            const list = py.list_new(@intCast(n)) orelse return null;
            for (results, 0..) |r, i| {
                const o = pyEncode(r) orelse {
                    py.decref(list);
                    return null;
                };
                _ = py.list_set(list, @intCast(i), o);
            }
            return list;
        }
    };
}

/// METH_FASTCALL run(handle, threads, batch, *other_args) of function k.
fn PyBatchEntry(comptime D: type, comptime k: usize) type {
    return struct {
        const name_z: [:0]const u8 = (D.functions[k] ++ "_batch\x00")[0 .. D.functions[k].len + 6 :0];
        var def: PyMethodDef = .{ .name = name_z.ptr, .meth = @ptrCast(&call), .flags = METH_FASTCALL, .doc = null };
        const nparams = blk: {
            const info = @typeInfo(@TypeOf(@field(D.PortType, D.functions[k]))).@"fn";
            break :blk info.param_types.len - @intFromBool(info.param_types.len > 0 and info.param_types[0].? == Allocator);
        };

        fn call(self: ?*PyObject, args: [*]const *PyObject, nargs: isize) callconv(.c) ?*PyObject {
            const me = self orelse return null;
            if (nargs < 3) return null;
            var ovf: c_int = 0;
            const h = py.long_as_ll(args[0], &ovf);
            const mode = py.long_as_ll(args[1], &ovf);
            if (ovf != 0 or h == 0 or mode < 0) return null;
            const st: *NativeBatch = @ptrFromInt(@as(usize, @intCast(h)));
            // Bit 32: number results as one tagged bytes object (run_array).
            const buffer = mode & py_batch_buffer != 0;
            const gil: GilMode = if (mode & py_batch_gil_off != 0) .off else if (mode & py_batch_gil_on != 0) .on else .auto;
            const threads: u32 = @intCast(@min(mode & (py_batch_buffer - 1), std.math.maxInt(u32)));
            inline for (0..nparams) |pi| {
                if (comptime pyBatchOk(@field(D.PortType, D.functions[k]), pi)) {
                    if (st.param == pi) return PyBatch(D, k, pi).run(st, me, args + 2, nargs - 2, threads, buffer, gil);
                }
            }
            return null;
        }
    };
}

fn exportPython(comptime D: type) void {
    const S = struct {
        /// Fills the C-API table. Returns 1, or 0 when `n` does not match
        /// this zart's table (the wrapper then keeps the JSON path).
        fn init(table: *const PyApi, n: u32) callconv(.c) u32 {
            if (n * @sizeOf(usize) != @sizeOf(PyApi)) return 0;
            py = table.*;
            py_ready = true;
            return 1;
        }
        /// A new function object for function `id` with `self` (see
        /// pyFallback), or None when the function keeps the JSON path.
        /// Call with the GIL held (ctypes.PyDLL).
        fn function(id: u32, self: *PyObject) callconv(.c) ?*PyObject {
            if (!py_ready) return null;
            inline for (D.functions, 0..) |n, k| {
                if (k == id) {
                    if (comptime !isFnDecl(D.PortType, n)) return pyNone();
                    if (comptime !pyNative(@field(D.PortType, n))) return pyNone();
                    return py.cmethod_new(&PyEntry(D, k).def, self, null, null);
                }
            }
            return pyNone();
        }
    };
    const NB = struct {
        /// A native batch of function `id` over argument `param` with the
        /// items of `list`, or 0 (then the wrapper uses za_batch_new).
        /// Call with the GIL held.
        fn new(id: u32, param: u32, list: *PyObject) callconv(.c) usize {
            if (!py_ready) return 0;
            inline for (D.functions, 0..) |n, k| {
                if (comptime isFnDecl(D.PortType, n)) if (k == id) {
                    const f = @field(D.PortType, n);
                    const np = @typeInfo(@TypeOf(f)).@"fn".param_types.len;
                    inline for (0..np) |pi| {
                        if (comptime pyBatchOk(f, pi)) if (pi == param) {
                            const st = allocator.create(NativeBatch) catch return 0;
                            st.* = .{ .fn_id = id, .param = param, .mem = .init(allocator), .run_mem = .init(allocator), .items = undefined, .len = 0 };
                            const ok = PyBatch(D, k, pi).fill(st, list) catch false;
                            if (!ok) {
                                free(@intFromPtr(st));
                                return 0;
                            }
                            return @intFromPtr(st);
                        };
                    }
                };
            }
            return 0;
        }
        fn free(h: usize) callconv(.c) void {
            if (h == 0) return;
            const st: *NativeBatch = @ptrFromInt(h);
            st.mem.deinit();
            st.run_mem.deinit();
            allocator.destroy(st);
        }
        /// The run function of function `id`'s native batches, or None.
        fn function(id: u32, self: *PyObject) callconv(.c) ?*PyObject {
            if (!py_ready) return null;
            inline for (D.functions, 0..) |n, k| {
                if (comptime isFnDecl(D.PortType, n)) if (k == id) return py.cmethod_new(&PyBatchEntry(D, k).def, self, null, null);
            }
            return pyNone();
        }
    };
    const O = struct {
        /// Sets the offset of the proxies' `_h` slot. Returns 1.
        fn init(slot: usize) callconv(.c) u32 {
            py_slot = slot;
            return 1;
        }
        /// The native constructor of class `id` (`ctx` as PyNewEntry), or
        /// None when init's arguments keep the JSON path.
        fn new(id: u32, ctx: *PyObject) callconv(.c) ?*PyObject {
            if (!py_ready) return null;
            inline for (D.functions, 0..) |n, k| {
                if (comptime !isFnDecl(D.PortType, n)) if (k == id) {
                    const T = ClassOf(D, k);
                    if (comptime !@hasDecl(T, "init")) return pyNone();
                    if (comptime !argsOk(T.init, 0, pyArgOk)) return pyNone();
                    return py.cmethod_new(&PyNewEntry(D, k).def, ctx, null, null);
                };
            }
            return pyNone();
        }
        /// A method descriptor of `cls` for method `name` of class `id`,
        /// or None when it keeps the JSON path. `ctx` (JSON-path method,
        /// raise_error) serves every proxy class of that class.
        fn method(id: u32, np: [*]const u8, nl: u32, cls: *PyObject, ctx: *PyObject) callconv(.c) ?*PyObject {
            if (!py_ready) return null;
            const name = np[0..nl];
            inline for (D.functions, 0..) |n, k| {
                if (comptime !isFnDecl(D.PortType, n)) if (k == id) {
                    const T = ClassOf(D, k);
                    inline for (@typeInfo(T).@"struct".decl_names) |dn| {
                        if (comptime pyMethodNative(T, dn)) if (std.mem.eql(u8, dn, name)) {
                            const E = PyMethodEntry(D, k, dn);
                            py.incref(ctx);
                            if (E.ctx) |old| py.decref(old);
                            E.ctx = ctx;
                            return py.descr_new_method(cls, &E.def);
                        };
                    }
                    return pyNone();
                };
            }
            return pyNone();
        }
        /// The native __del__ descriptor of `cls`.
        fn free(cls: *PyObject) callconv(.c) ?*PyObject {
            if (!py_ready) return null;
            if (py_slot == 0) return pyNone();
            return py.descr_new_method(cls, &PyFreeEntry.def);
        }
    };
    @export(&O.init, .{ .name = "za_py_obj_init" });
    @export(&O.new, .{ .name = "za_py_obj_new" });
    @export(&O.method, .{ .name = "za_py_method" });
    @export(&O.free, .{ .name = "za_py_obj_free" });
    @export(&S.init, .{ .name = "za_py_init" });
    @export(&S.function, .{ .name = "za_py_function" });
    @export(&NB.new, .{ .name = "za_py_batch_new" });
    @export(&NB.free, .{ .name = "za_py_batch_free" });
    @export(&NB.function, .{ .name = "za_py_batch_function" });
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
    if (comptime builtin.os.tag == .windows) {
        // 100 ns units since 1601.
        const t: i128 = std.os.windows.ntdll.RtlGetSystemTimePrecise();
        return (t - 116444736000000000) * 100;
    }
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
    out_retain: Retain = .{},
    /// Each thread's result memory, kept between runs.
    slot_mem: []SlotMem = &.{},
    est: Estimate = .{},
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

/// The items of one batch run, claimed by its threads in guided chunks: a
/// quarter of each thread's share of what is left, at least `min_chunk`.
/// Static equal slices made the run wait for the slowest one (costs are
/// rarely even, and the 15 cores of an M5 Pro are two speeds); chunks that
/// shrink toward the end let fast threads take the rest. Each hot word has
/// its own cache line: `next` changes on every claim, and `first_err` is
/// read before every item.
const Queue = struct {
    next: std.atomic.Value(usize) align(std.atomic.cache_line),
    /// The lowest failed index (the run's error), or no_error.
    first_err: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(no_error),
    end: usize,
    workers: usize = 1,

    const min_chunk = 16;

    fn init(lo: usize, end: usize) Queue {
        return .{ .next = .init(lo), .end = end };
    }

    /// The next range of items, or null when none is left or an earlier
    /// item failed. Items below the first error all run (ranges are claimed
    /// in order), so the error reported is the one a loop would raise.
    fn claim(q: *Queue) ?[2]usize {
        var lo = q.next.load(.monotonic);
        while (true) {
            if (lo >= q.end or lo > q.stopAt()) return null;
            const size = @max(min_chunk, (q.end - lo) / (4 * q.workers));
            const hi = @min(q.end, lo + size);
            lo = q.next.cmpxchgWeak(lo, hi, .monotonic, .monotonic) orelse return .{ lo, hi };
        }
    }

    fn stopAt(q: *Queue) usize {
        return q.first_err.load(.monotonic);
    }

    fn fail(q: *Queue, i: usize) void {
        _ = q.first_err.fetchMin(i, .monotonic);
    }
};

/// Batch worker stacks: 1 MiB unless ZIG_ANYTHING_STACK_KB says otherwise.
/// Zig's default (16 MiB) costs about 34 us more per thread to map.
fn workerStack() usize {
    const S = struct {
        var bytes: usize = 0;
    };
    const known = @atomicLoad(usize, &S.bytes, .monotonic);
    if (known != 0) return known;
    var b: usize = 1 << 20;
    if (comptime builtin.link_libc) if (std.c.getenv("ZIG_ANYTHING_STACK_KB")) |v| {
        if (std.fmt.parseInt(usize, std.mem.span(v), 10)) |kb| b = @max(64, kb) * 1024 else |_| {}
    };
    @atomicStore(usize, &S.bytes, b, .monotonic);
    return b;
}

fn spawnWorker(comptime f: anytype, args: anytype) ?std.Thread {
    return std.Thread.spawn(.{ .stack_size = workerStack() }, f, args) catch null;
}

const is_darwin = builtin.os.tag.isDarwin();

/// Sleeps while `p.*` is `expect` (or until a wake; callers loop).
fn futexWait(p: *const u32, expect: u32) void {
    switch (builtin.os.tag) {
        .linux => _ = std.os.linux.futex_4arg(p, .{ .cmd = .WAIT, .private = true }, expect, null),
        .windows => {
            var e = expect;
            _ = std.os.windows.ntdll.RtlWaitOnAddress(p, &e, 4, null);
        },
        else => if (comptime is_darwin) {
            _ = std.c.__ulock_wait(.{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true }, p, expect, 0);
        } else unreachable,
    }
}

/// Wakes one thread sleeping on `p`.
fn futexWake(p: *const u32) void {
    switch (builtin.os.tag) {
        .linux => _ = std.os.linux.futex_3arg(p, .{ .cmd = .WAKE, .private = true }, 1),
        .windows => std.os.windows.ntdll.RtlWakeAddressSingle(p),
        else => if (comptime is_darwin) {
            _ = std.c.__ulock_wake(.{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true }, p, 0);
        } else unreachable,
    }
}

/// Batch threads that stay parked between runs. Starting 15 threads cost
/// 88-138 us per run; waking parked ones costs a fraction of that, and the
/// threads keep their scratch arenas, so memory is not mapped and faulted
/// again on every run. Each thread has its own wake word on its own cache
/// line: a run wakes only the threads it uses. One run uses the pool at a
/// time; another run at the same moment (or one inside a pool thread)
/// starts its own threads as before. The threads live until the process
/// ends (a forked child starts new ones).
const pool = struct {
    const max_threads = 63;
    const supported = can_thread and builtin.link_libc and
        (builtin.os.tag == .linux or builtin.os.tag == .windows or is_darwin);
    const posix = builtin.os.tag != .windows;

    const Job = struct {
        run: *const fn (*anyopaque, usize) void,
        ctx: *anyopaque,
        /// Pool threads still running this job.
        pending: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
    };

    const Slot = struct {
        /// The caller adds 1 to hand this thread `job`.
        epoch: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
        job: ?*Job = null,
        index: usize = 0,
    };

    var slots: [max_threads]Slot = @splat(.{});
    var started: usize = 0;
    var busy: std.atomic.Value(u32) = .init(0);
    var owner: if (posix) std.c.pid_t else void = if (posix) 0 else {};
    /// macOS: the QoS class of the thread that started the pool; its
    /// threads take the same one (no affinity: macOS has none to set).
    var qos: c_uint = 0;
    var qos_rel: c_int = 0;

    fn acquire() bool {
        if (comptime !supported) return false;
        if (busy.cmpxchgStrong(0, 1, .acquire, .monotonic) != null) return false;
        if (comptime posix) {
            const pid = std.c.getpid();
            if (pid != owner) {
                // A forked child has none of the parent's threads.
                started = 0;
                slots = @splat(.{});
                owner = pid;
            }
        }
        return true;
    }

    fn release() void {
        busy.store(0, .release);
    }

    /// Makes up to `want` threads ready; returns how many are.
    fn ensure(want: usize) usize {
        const n = @min(want, max_threads);
        if (started < n and comptime is_darwin) {
            var c: std.c.qos_class_t = undefined;
            if (std.c.pthread_get_qos_class_np(std.c.pthread_self(), &c, &qos_rel) == 0) qos = @backingInt(c);
        }
        while (started < n) {
            const s = &slots[started];
            s.* = .{ .index = started + 1 };
            const t = std.Thread.spawn(.{ .stack_size = workerStack() }, loop, .{s}) catch break;
            t.detach();
            started += 1;
        }
        return @min(started, n);
    }

    fn loop(s: *Slot) void {
        if (comptime is_darwin) if (qos != 0) {
            _ = std.c.pthread_set_qos_class_self_np(@fromBackingInt(@intCast(qos)), qos_rel);
        };
        var seen: u32 = 0;
        while (true) {
            var e = s.epoch.load(.acquire);
            while (e == seen) {
                futexWait(&s.epoch.raw, seen);
                e = s.epoch.load(.acquire);
            }
            seen = e;
            const job = s.job.?;
            job.run(job.ctx, s.index);
            if (job.pending.fetchSub(1, .acq_rel) == 1) futexWake(&job.pending.raw);
        }
    }

    /// Runs `job` on the caller (index 0) and pool threads 1..extra.
    fn run(job: *Job, extra: usize) void {
        job.pending.store(@intCast(extra), .monotonic);
        for (slots[0..extra]) |*s| {
            s.job = job;
            _ = s.epoch.fetchAdd(1, .release);
            futexWake(&s.epoch.raw);
        }
        job.run(job.ctx, 0);
        // The others finish at about the same time (guided chunks): spin a
        // little before sleeping.
        var spins: u32 = 0;
        while (true) {
            const p = job.pending.load(.acquire);
            if (p == 0) break;
            if (spins < 1 << 12) {
                spins += 1;
                std.atomic.spinLoopHint();
            } else futexWait(&job.pending.raw, p);
        }
    }
};

/// Work one more thread must get to pay for waking it (about 0.8 us on an
/// M5 Pro; 20 us keeps that under 5%) or starting it (no pool).
const ns_per_worker: u64 = if (pool.supported) 20 * std.time.ns_per_us else 250 * std.time.ns_per_us;

/// Runs `all(&chunks[w])` for every w below `workers`, chunk 0 on this
/// thread: on the pool when it is free, else on new threads (`spawned`
/// also frees the thread's scratch). Returns this thread's time in ns.
fn runParallel(comptime C: type, comptime all: fn (*C) void, comptime spawned: fn (*C) void, chunks: []C, workers: usize) u64 {
    if (comptime !can_thread) return timed(C, all, &chunks[0]);
    if (workers <= 1) return timed(C, all, &chunks[0]);
    if (pool.acquire()) {
        defer pool.release();
        const extra = pool.ensure(workers - 1);
        const Ctx = struct {
            fn go(p: *anyopaque, w: usize) void {
                const cs: [*]C = @ptrCast(@alignCast(p));
                if (w == 0) caller_ns = timed(C, all, &cs[0]) else all(&cs[w]);
            }
        };
        var job: pool.Job = .{ .run = Ctx.go, .ctx = chunks.ptr };
        pool.run(&job, extra);
        return caller_ns;
    }
    var handles: [pool.max_threads + 1]?std.Thread = @splat(null);
    const w = @min(workers, handles.len);
    for (chunks[1..w], 1..) |*c, k| handles[k] = spawnWorker(spawned, .{c});
    const ns = timed(C, all, &chunks[0]);
    for (handles[1..w]) |h| if (h) |t| t.join();
    return ns;
}

/// The caller's time in the last pool run (set on the caller's thread).
threadlocal var caller_ns: u64 = 0;

fn timed(comptime C: type, comptime all: fn (*C) void, c: *C) u64 {
    const t0 = monoNs();
    all(c);
    return monoNs() -| t0;
}

/// Per-item cost of a batch, from the caller's own items: a moving
/// average over runs, 0 while unknown. Later runs size their threads from
/// it instead of running a timed probe first.
const Estimate = struct {
    ns: u64 = 0,

    fn add(e: *Estimate, ns: u64, items: u64) void {
        if (items == 0 or ns == 0) return;
        const x = @max(1, ns / items);
        e.ns = if (e.ns == 0) x else (3 * e.ns + x) / 4;
    }

    /// Threads worth using for `n` items, at most `want`.
    fn workers(e: Estimate, n: usize, want: usize) usize {
        return @max(1, @min(want, n * e.ns / ns_per_worker));
    }
};

/// One batch thread's memory for result texts, kept between runs.
const SlotMem = struct {
    arena: std.heap.ArenaAllocator,
    retain: Retain = .{},
};

/// One thread's part of a batch run (thread 0 is the caller).
const Chunk = struct {
    q: *Queue,
    fn_id: u32,
    param: u32,
    items: Items,
    /// This chunk's copy of the arguments; the batched slot changes per item.
    args: []Value,
    results: [][]const u8,
    /// Packed results (bits per item), or null for JSON results.
    bits: ?[]u64,
    mem: *SlotMem,
    /// Calls made, added to stats.calls once per run.
    calls: u64 = 0,
    err_index: usize = no_error,
    err_text: []const u8 = &.{},
    oom: bool = false,
};

fn runItems(comptime D: type, c: *Chunk, lo: usize, hi: usize) void {
    const a = c.mem.arena.allocator();
    var i = lo;
    while (i < hi) : (i += 1) {
        // An earlier item already failed: the result is that error.
        if (i > c.q.stopAt()) return;
        c.args[c.param] = c.items.get(i);
        const slot = if (c.bits) |b| &b[i] else null;
        const out = D.callValues(c.fn_id, c.args, slot) catch return markOom(c);
        c.calls += 1;
        const res = out orelse continue;
        const t = tagged(res);
        if (t.tag == 'e') {
            c.err_index = i;
            c.err_text = a.dupe(u8, t.body) catch return markOom(c);
            c.q.fail(i);
            return;
        }
        c.results[i] = a.dupe(u8, t.body) catch return markOom(c);
    }
}

fn runChunk(comptime D: type, c: *Chunk) void {
    while (c.q.claim()) |r| runItems(D, c, r[0], r[1]);
}

fn markOom(c: *Chunk) void {
    c.oom = true;
    c.q.fail(0);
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
    if (comptime builtin.os.tag == .windows) {
        const w = std.os.windows;
        var c: w.LARGE_INTEGER = 0;
        var f: w.LARGE_INTEGER = 0;
        if (!w.ntdll.RtlQueryPerformanceCounter(&c).toBool() or !w.ntdll.RtlQueryPerformanceFrequency(&f).toBool() or f <= 0) return 0;
        return @intCast(@divTrunc(@as(i128, c) * std.time.ns_per_s, f));
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Items a batch first runs on the calling thread to time the function,
/// on its first run (later runs use its Estimate).
const batch_probe = 512;

/// Runs the function over every item with the other arguments in
/// `args_text` (a JSON array without the batched one), on up to `threads`
/// threads (0: one per CPU). Writes the tagged result to `st.result`.
fn runBatch(comptime D: type, st: *BatchState, args_text: []const u8, threads: u32) Allocator.Error!void {
    st.out_retain.reset(&st.out);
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
    var want: usize = if (threads == 0) (if (can_thread) std.Thread.getCpuCount() catch 1 else 1) else threads;
    if (!can_thread) want = 1;
    want = @min(want, pool.max_threads + 1);
    // With threads == 0 a batch uses as many threads as its estimated time
    // pays for (waking a thread costs more than whole runs of a cheap
    // function). The first run times its first items on this thread.
    const probe = if (threads == 0 and want > 1 and st.est.ns == 0) @min(n, batch_probe) else 0;
    var workers = @max(1, @min(want, (n - probe) / Queue.min_chunk));
    if (threads == 0 and st.est.ns != 0) workers = @min(workers, st.est.workers(n, want));
    var q: Queue = .init(probe, n);
    const chunks = try oa.alloc(Chunk, workers);
    try growSlots(st, workers);
    for (chunks, st.slot_mem[0..workers]) |*c, *m| {
        m.retain.reset(&m.arena);
        const args = try oa.alloc(Value, other.?.len + 1);
        @memcpy(args[0..st.param], other.?[0..st.param]);
        @memcpy(args[st.param + 1 ..], other.?[st.param..]);
        c.* = .{
            .q = &q,
            .fn_id = st.fn_id,
            .param = st.param,
            .items = st.items,
            .args = args,
            .results = results,
            .bits = bits,
            .mem = m,
        };
    }
    if (probe > 0) {
        const t0 = monoNs();
        runItems(D, &chunks[0], 0, probe);
        st.est.add(monoNs() -| t0, chunks[0].calls);
        if (st.est.ns != 0) workers = @min(workers, st.est.workers(n - probe, want));
    }
    q.workers = workers;
    const Run = struct {
        fn all(c: *Chunk) void {
            runChunk(D, c);
        }
        fn spawned(c: *Chunk) void {
            workerMain(D, c);
        }
    };
    const before = chunks[0].calls;
    const ns = runParallel(Chunk, Run.all, Run.spawned, chunks, workers);
    if (threads == 0) st.est.add(ns, chunks[0].calls - before);
    var calls: u64 = 0;
    for (chunks) |*c| calls += c.calls;
    _ = statAdd(&stats.calls, calls);

    const first_err = q.stopAt();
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

fn destroyBatch(st: *BatchState) void {
    for (st.slot_mem) |*m| m.arena.deinit();
    allocator.free(st.slot_mem);
    st.mem.deinit();
    st.out.deinit();
    allocator.destroy(st);
}

/// At least `n` kept slot arenas.
fn growSlots(st: *BatchState, n: usize) Allocator.Error!void {
    if (st.slot_mem.len >= n) return;
    const more = try allocator.alloc(SlotMem, n);
    @memcpy(more[0..st.slot_mem.len], st.slot_mem);
    for (more[st.slot_mem.len..]) |*m| m.* = .{ .arena = .init(allocator) };
    allocator.free(st.slot_mem);
    st.slot_mem = more;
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
            destroyBatch(st);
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

fn outText(r: ZaArg) []const u8 {
    return @as([*]const u8, @ptrFromInt(@as(usize, @intCast(r.a))))[0..@intCast(r.n)];
}

test "typed calls (za_call_v) decode as the JSON path does" {
    defer if (scratch) |*sc| {
        sc.arena.deinit();
        scratch = null;
    };
    var out: ZaArg = undefined;
    // add(i64, i64): typed i64 result.
    try std.testing.expectEqual(v_ok, callTyped(TD, 0, &.{ .{ .tag = za_i64, .a = @bitCast(@as(i64, -3)) }, .{ .tag = za_i64, .a = 5 } }, &out));
    try std.testing.expectEqual(za_i64, out.tag);
    try std.testing.expectEqual(@as(i64, 2), @as(i64, @bitCast(out.a)));
    // A float for an int parameter: the JSON path's TypeError.
    try std.testing.expectEqual(v_err, callTyped(TD, 0, &.{ .{ .tag = za_f64, .a = @bitCast(@as(f64, 1.5)) }, .{ .tag = za_i64, .a = 5 } }, &out));
    try std.testing.expectEqualStrings("{\"type\":\"TypeError\",\"message\":\"argument 1: expected i64\"}", outText(out));
    // Wrong count.
    try std.testing.expectEqual(v_err, callTyped(TD, 0, &.{.{ .tag = za_i64, .a = 1 }}, &out));
    try std.testing.expectEqualStrings("{\"type\":\"TypeError\",\"message\":\"expected 2 arguments, got 1\"}", outText(out));
    // div: a port error with its message.
    try std.testing.expectEqual(v_err, callTyped(TD, 2, &.{ .{ .tag = za_f64, .a = @bitCast(@as(f64, 1)) }, .{ .tag = za_i64, .a = 0 } }, &out));
    try std.testing.expectEqualStrings("{\"type\":\"ZeroDivisionError\",\"message\":\"float division by zero\"}", outText(out));
    // hsv: a tuple of floats.
    try std.testing.expectEqual(v_ok, callTyped(TD, 1, &.{ .{ .tag = za_f64, .a = @bitCast(@as(f64, 0.5)) }, .{ .tag = za_i64, .a = 1 }, .{ .tag = za_f64, .a = @bitCast(@as(f64, 2)) } }, &out));
    try std.testing.expectEqual(za_tuple, out.tag);
    try std.testing.expectEqual(@as(u64, 3), out.n);
    const items = @as([*]const ZaArg, @ptrFromInt(@as(usize, @intCast(out.a))))[0..3];
    try std.testing.expectEqual(@as(f64, 1), @as(f64, @bitCast(items[1].a)));
    // upper: UTF-8 text in and out; UTF-16 text in.
    const s = "abc";
    try std.testing.expectEqual(v_ok, callTyped(TD, 3, &.{.{ .tag = za_str, .a = @intFromPtr(s.ptr), .n = s.len }}, &out));
    try std.testing.expectEqualStrings("ABC", outText(out));
    const u = [_]u16{ 'x', 0xe9 };
    try std.testing.expectEqual(v_ok, callTyped(TD, 3, &.{.{ .tag = za_str16, .a = @intFromPtr(&u), .n = 2 }}, &out));
    try std.testing.expectEqualStrings("X\u{e9}", outText(out));
    // Not valid Unicode: the host must use the JSON path.
    const bad = "\xff";
    try std.testing.expectEqual(v_fallback, callTyped(TD, 3, &.{.{ .tag = za_str, .a = @intFromPtr(bad.ptr), .n = 1 }}, &out));
    const lone = [_]u16{0xd800};
    try std.testing.expectEqual(v_fallback, callTyped(TD, 3, &.{.{ .tag = za_str16, .a = @intFromPtr(&lone), .n = 1 }}, &out));
    // maybe: null in, null out.
    try std.testing.expectEqual(v_ok, callTyped(TD, 4, &.{.{ .tag = za_null }}, &out));
    try std.testing.expectEqual(za_null, out.tag);
    // sum: a list of floats in place, and a list of ZaArg.
    const xs = [_]f64{ 1.5, 2.5 };
    try std.testing.expectEqual(v_ok, callTyped(TD, 5, &.{.{ .tag = za_f64s, .a = @intFromPtr(&xs), .n = 2 }}, &out));
    try std.testing.expectEqual(@as(f64, 4), @as(f64, @bitCast(out.a)));
    const ys = [_]ZaArg{ .{ .tag = za_i64, .a = 2 }, .{ .tag = za_f64, .a = @bitCast(@as(f64, 0.5)) } };
    try std.testing.expectEqual(v_ok, callTyped(TD, 5, &.{.{ .tag = za_list, .a = @intFromPtr(&ys), .n = 2 }}, &out));
    try std.testing.expectEqual(@as(f64, 2.5), @as(f64, @bitCast(out.a)));
    // big: an i128 result crosses as JSON (the $int marker).
    try std.testing.expectEqual(v_json, callTyped(TD, 6, &.{}, &out));
    try std.testing.expectEqualStrings("{\"$int\":\"1152921504606846976\"}", outText(out));
    // isum(Allocator, label, ?[]const i32): an i64 list in place; 2^53+1 as
    // the $int marker the JSON path would send (out of i32 range: TypeError).
    const label = "l";
    const ns = [_]i64{ 1, 2, 3 };
    try std.testing.expectEqual(v_ok, callTyped(TD, 7, &.{ .{ .tag = za_str, .a = @intFromPtr(label.ptr), .n = 1 }, .{ .tag = za_i64s, .a = @intFromPtr(&ns), .n = 3 } }, &out));
    try std.testing.expectEqual(@as(i64, 6), @as(i64, @bitCast(out.a)));
    const huge = [_]i64{(1 << 53) + 1};
    try std.testing.expectEqual(v_err, callTyped(TD, 7, &.{ .{ .tag = za_str, .a = @intFromPtr(label.ptr), .n = 1 }, .{ .tag = za_i64s, .a = @intFromPtr(&huge), .n = 1 } }, &out));
}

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
    destroyBatch(st);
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

test "guided chunks: the lowest failing index wins on many threads" {
    // 5000 items, zeros at 4100, 2900 and 4999: threads claim ranges out
    // of step, and every run must still report 2900.
    var items: std.ArrayList(u8) = .empty;
    defer items.deinit(std.testing.allocator);
    try items.append(std.testing.allocator, '[');
    for (0..5000) |i| {
        if (i > 0) try items.append(std.testing.allocator, ',');
        try items.appendSlice(std.testing.allocator, if (i == 4100 or i == 2900 or i == 4999) "0" else "2");
    }
    try items.append(std.testing.allocator, ']');
    const st = try batchFor(2, 1, items.items);
    defer freeBatch(st);
    for (0..20) |_| for ([_]u32{ 3, 8, 16 }) |threads| {
        try runBatch(TD, st, "[1]", threads);
        try std.testing.expectEqualStrings("e{\"index\":2900,\"type\":\"ZeroDivisionError\",\"message\":\"float division by zero\"}", st.result);
    };
    // Every item runs once when nothing fails.
    var q: Queue = .init(0, 100_003);
    q.workers = 7;
    var seen: usize = 0;
    var last: usize = 0;
    while (q.claim()) |r| {
        try std.testing.expectEqual(last, r[0]);
        try std.testing.expect(r[1] > r[0]);
        seen += r[1] - r[0];
        last = r[1];
    }
    try std.testing.expectEqual(@as(usize, 100_003), seen);
}

test "pool threads are reused, and a second concurrent run still works" {
    // add(item, 10) over 3000 items, sum checked.
    var items: std.ArrayList(u8) = .empty;
    defer items.deinit(std.testing.allocator);
    try items.append(std.testing.allocator, '[');
    for (0..3000) |i| {
        if (i > 0) try items.append(std.testing.allocator, ',');
        try items.print(std.testing.allocator, "{d}", .{i});
    }
    try items.append(std.testing.allocator, ']');
    const Check = struct {
        fn sum(result: []const u8) !u64 {
            try std.testing.expect(std.mem.startsWith(u8, result, "o["));
            var total: u64 = 0;
            var it = std.mem.tokenizeAny(u8, result[2 .. result.len - 1], ",");
            var k: u64 = 0;
            while (it.next()) |t| : (k += 1) total += try std.fmt.parseInt(u64, t, 10);
            try std.testing.expectEqual(@as(u64, 3000), k);
            return total;
        }
        fn many(st: *BatchState, ok: *bool) void {
            for (0..30) |_| {
                runBatch(TD, st, "[10]", 6) catch return;
                const got = sum(st.result) catch return;
                if (got != 3000 * 2999 / 2 + 3000 * 10) return;
            }
            ok.* = true;
        }
    };
    const a = try batchFor(0, 0, items.items);
    defer freeBatch(a);
    const b = try batchFor(0, 0, items.items);
    defer freeBatch(b);
    var ok_a = false;
    var ok_b = false;
    const t = try std.Thread.spawn(.{}, Check.many, .{ b, &ok_b });
    Check.many(a, &ok_a);
    t.join();
    try std.testing.expect(ok_a and ok_b);
    // Repeated runs reuse the parked threads.
    const started = pool.started;
    if (pool.supported) try std.testing.expect(started >= 5);
    for (0..20) |_| try runBatch(TD, a, "[10]", 6);
    try std.testing.expectEqual(started, pool.started);
    // threads == 0: the first run probes, later runs use the estimate.
    for (0..5) |_| {
        try runBatch(TD, a, "[10]", 0);
        try std.testing.expectEqual(@as(u64, 3000 * 2999 / 2 + 3000 * 10), try Check.sum(a.result));
    }
    try std.testing.expect(a.est.ns > 0);
}

test "retain follows the recent peak and decays" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var r: Retain = .{};
    _ = try arena.allocator().alloc(u8, 3 << 20);
    r.reset(&arena);
    // The 3 MiB stays for the next call.
    try std.testing.expect(arena.queryCapacity() >= 3 << 20);
    // Small calls bring it down to the floor.
    for (0..200) |_| {
        _ = try arena.allocator().alloc(u8, 100);
        r.reset(&arena);
    }
    try std.testing.expect(arena.queryCapacity() <= Retain.floor);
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
