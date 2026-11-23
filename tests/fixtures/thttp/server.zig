//! Zig port of tests/fixtures/thttp/server.py on a plain TCP socket.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const port = std.fmt.parseInt(u16, init.environ_map.get("PORT") orelse "8080", 10) catch 8080;
    const addr = try Io.net.IpAddress.parse("127.0.0.1", port);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    while (true) {
        var stream = server.accept(io) catch continue;
        defer stream.close(io);
        var arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer arena.deinit();
        handle(arena.allocator(), io, stream) catch {};
    }
}

fn handle(arena: std.mem.Allocator, io: Io, stream: Io.net.Stream) !void {
    var rbuf: [16384]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const r = &sr.interface;
    const request_line = std.mem.trimEnd(u8, try r.takeDelimiterExclusive('\n'), "\r");
    r.toss(1);
    var content_length: usize = 0;
    while (true) {
        const line = std.mem.trimEnd(u8, try r.takeDelimiterExclusive('\n'), "\r");
        r.toss(1);
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), "content-length")) {
            content_length = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch 0;
        }
    }
    const body = try r.readAlloc(arena, content_length);
    var parts = std.mem.tokenizeScalar(u8, request_line, ' ');
    const method = parts.next() orelse return;
    const target = parts.next() orelse return;

    var wbuf: [16384]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    const w = &sw.interface;
    const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
    const query = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[q + 1 ..] else "";

    if (std.mem.eql(u8, method, "GET")) {
        if (std.mem.eql(u8, path, "/hello")) return send(w, 200, "text/plain", "hello\n");
        if (std.mem.eql(u8, path, "/upper")) {
            const s = try std.ascii.allocUpperString(arena, queryValue(query, "s"));
            return send(w, 200, "text/plain", s);
        }
        if (std.mem.startsWith(u8, path, "/div/")) {
            var it = std.mem.splitScalar(u8, path["/div/".len..], '/');
            const a_txt = it.next() orelse "";
            const b_txt = it.next() orelse "";
            if (it.next() == null and b_txt.len > 0) {
                const a = std.fmt.parseInt(i64, a_txt, 10) catch return send(w, 400, "application/json", "{\"error\": \"invalid integer\"}");
                const b = std.fmt.parseInt(i64, b_txt, 10) catch return send(w, 400, "application/json", "{\"error\": \"invalid integer\"}");
                if (b == 0) return send(w, 400, "application/json", "{\"error\": \"division by zero\"}");
                return send(w, 200, "application/json", try std.fmt.allocPrint(arena, "{{\"q\": {d}}}", .{@divFloor(a, b)}));
            }
        }
        if (std.mem.eql(u8, path, "/now")) {
            const ts = Io.Timestamp.now(io, .real);
            const us: i64 = @intCast(@divFloor(ts.nanoseconds, 1000));
            const secs: u64 = @intCast(@divFloor(us, 1_000_000));
            const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
            const yd = es.getEpochDay().calculateYearDay();
            const md = yd.calculateMonthDay();
            const ds = es.getDaySeconds();
            const pid = if (builtin.os.tag == .linux) std.os.linux.getpid() else 0;
            return send(w, 200, "application/json", try std.fmt.allocPrint(arena, "{{\"time\": \"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}+00:00\", \"pid\": {d}}}", .{
                yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(), @as(u64, @intCast(@mod(us, 1_000_000))), pid,
            }));
        }
    } else if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/echo")) {
        var aw: Io.Writer.Allocating = .init(arena);
        try aw.writer.print("{{\"len\": {d}, \"body\": ", .{body.len});
        try writePyJsonString(&aw.writer, body);
        try aw.writer.writeByte('}');
        return send(w, 200, "application/json", aw.written());
    }
    return send(w, 404, "text/plain", "not found\n");
}

fn queryValue(query: []const u8, key: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (std.mem.eql(u8, kv[0..eq], key)) return kv[eq + 1 ..];
    }
    return "";
}

/// Python json.dumps string: ASCII only, \uXXXX for everything else.
fn writePyJsonString(w: *Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    const view = std.unicode.Utf8View.init(s) catch return w.writeAll("\"");
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0x08 => try w.writeAll("\\b"),
        0x0c => try w.writeAll("\\f"),
        0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try w.writeByte(@intCast(cp)),
        else => if (cp < 0x10000) try w.print("\\u{x:0>4}", .{cp}) else {
            const v = cp - 0x10000;
            try w.print("\\u{x:0>4}\\u{x:0>4}", .{ 0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff) });
        },
    };
    try w.writeByte('"');
}

fn send(w: *Io.Writer, status: u16, ctype: []const u8, body: []const u8) !void {
    const reason = switch (status) {
        200 => "OK",
        400 => "Bad Request",
        else => "Not Found",
    };
    try w.print("HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, reason, ctype, body.len });
    try w.writeAll(body);
    try w.flush();
}
