//! `zig-anything mcp`: a Model Context Protocol server over stdio
//! (newline-delimited JSON-RPC 2.0). Each tool call runs the same code as
//! the CLI command and returns its output as text.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const tools = @import("tools.zig");

pub const Dispatch = *const fn (Allocator, Io, *const std.process.Environ.Map, []const [:0]const u8, *Io.Writer, *Io.Writer) anyerror!u8;

const protocol_version = "2025-06-18";

pub fn serve(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, version: []const u8, dispatch: Dispatch) !u8 {
    var in_buf: [1 << 20]u8 = undefined;
    var in_r = Io.File.stdin().readerStreaming(io, &in_buf);
    var out_buf: [64 << 10]u8 = undefined;
    var out_w = Io.File.stdout().writer(io, &out_buf);
    const out = &out_w.interface;

    while (true) {
        const line = in_r.interface.takeDelimiter('\n') catch |e| switch (e) {
            error.StreamTooLong => return error.MessageTooLong,
            else => return e,
        } orelse break;
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) continue;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const reply = handle(arena, io, env, version, dispatch, trimmed) catch |e| try std.fmt.allocPrint(arena,
            \\{{"jsonrpc":"2.0","id":null,"error":{{"code":-32603,"message":"{s}"}}}}
        , .{@errorName(e)});
        if (reply) |r| {
            try out.writeAll(r);
            try out.writeByte('\n');
            try out.flush();
        }
    }
    return 0;
}

fn idText(arena: Allocator, id: ?std.json.Value) ![]const u8 {
    const v = id orelse return "null";
    var aw: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(v, .{}, &aw.writer);
    return aw.written();
}

/// Returns the response line, or null for notifications.
pub fn handle(arena: Allocator, io: Io, env: *const std.process.Environ.Map, version: []const u8, dispatch: Dispatch, line: []const u8) !?[]const u8 {
    const msg = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch {
        return @as(?[]const u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error\"}}");
    };
    if (msg != .object) return "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"invalid request\"}}";
    const id = msg.object.get("id");
    const method_v = msg.object.get("method") orelse return null; // a response: ignore
    if (method_v != .string) return null;
    const method = method_v.string;
    const params = msg.object.get("params");
    if (id == null) return null; // notification (notifications/initialized, ...)
    const idt = try idText(arena, id);

    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},", .{idt});
    if (std.mem.eql(u8, method, "initialize")) {
        var pv: []const u8 = protocol_version;
        if (params) |p| if (p == .object) if (p.object.get("protocolVersion")) |v| if (v == .string) {
            pv = v.string;
        };
        try w.writeAll("\"result\":{\"protocolVersion\":");
        try std.json.Stringify.encodeJsonString(pv, .{}, w);
        try w.print(",\"capabilities\":{{\"tools\":{{\"listChanged\":false}}}},\"serverInfo\":{{\"name\":\"zig-anything\",\"version\":\"{s}\"}},", .{version});
        try w.writeAll("\"instructions\":\"zig-anything ports code to Zig and proves it behaves the same. Typical loop: bridge -> record -> edit zig/<unit>/src/port.zig -> diff -> gate -> enable. For whole programs: app_record -> app_replay.\"}}");
    } else if (std.mem.eql(u8, method, "ping")) {
        try w.writeAll("\"result\":{}}");
    } else if (std.mem.eql(u8, method, "tools/list")) {
        try w.writeAll("\"result\":{\"tools\":[");
        for (tools.all, 0..) |t, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try std.json.Stringify.encodeJsonString(t.name, .{}, w);
            try w.writeAll(",\"description\":");
            try std.json.Stringify.encodeJsonString(t.desc, .{}, w);
            try w.writeAll(",\"inputSchema\":");
            try tools.writeSchema(w, t);
            try w.writeByte('}');
        }
        try w.writeAll("]}}");
    } else if (std.mem.eql(u8, method, "tools/call")) {
        const p = params orelse return try errorReply(arena, idt, -32602, "missing params");
        if (p != .object) return try errorReply(arena, idt, -32602, "params must be an object");
        const name = p.object.get("name") orelse return try errorReply(arena, idt, -32602, "missing tool name");
        if (name != .string) return try errorReply(arena, idt, -32602, "tool name must be a string");
        var tool: ?tools.Tool = null;
        for (tools.all) |t| if (std.mem.eql(u8, t.name, name.string)) {
            tool = t;
        };
        const t = tool orelse return try errorReply(arena, idt, -32602, "unknown tool");
        const argv = tools.toArgv(arena, t, p.object.get("arguments")) catch |e| {
            return try toolResult(arena, idt, try std.fmt.allocPrint(arena, "invalid arguments: {s}", .{@errorName(e)}), true);
        };
        var zargs: std.ArrayList([:0]const u8) = .empty;
        for (argv) |s| try zargs.append(arena, try arena.dupeSentinel(u8, s, 0));
        var out_aw: Io.Writer.Allocating = .init(arena);
        var err_aw: Io.Writer.Allocating = .init(arena);
        const code = dispatch(arena, io, env, zargs.items, &out_aw.writer, &err_aw.writer) catch |e| switch (e) {
            error.Usage, error.Reported, error.NoRecording => 2,
            else => blk: {
                try err_aw.writer.print("error: {s}\n", .{@errorName(e)});
                break :blk 2;
            },
        };
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, out_aw.written());
        if (err_aw.written().len > 0) {
            if (text.items.len > 0) try text.append(arena, '\n');
            try text.appendSlice(arena, err_aw.written());
        }
        try text.print(arena, "\n(exit code {d})", .{code});
        return try toolResult(arena, idt, text.items, code != 0);
    } else {
        return try errorReply(arena, idt, -32601, "method not found");
    }
    return aw.written();
}

fn errorReply(arena: Allocator, idt: []const u8, code: i32, message: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}", .{ idt, code, message });
}

fn toolResult(arena: Allocator, idt: []const u8, text: []const u8, is_error: bool) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":", .{idt});
    try std.json.Stringify.encodeJsonString(text, .{}, w);
    try w.print("}}],\"isError\":{s}}}}}", .{if (is_error) "true" else "false"});
    return aw.written();
}
