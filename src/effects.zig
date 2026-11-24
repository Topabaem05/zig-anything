//! Side effects of a whole-app run: email and webhooks the program sends.
//!
//! `app record --effects smtp,http` (and the same replay) starts local
//! sinks on 127.0.0.1 and gives the program their addresses:
//!
//!   smtp   SMTP_HOST, SMTP_PORT, ZIG_ANYTHING_SMTP=host:port
//!          A minimal SMTP server that accepts every message.
//!   http   WEBHOOK_URL, ZIG_ANYTHING_WEBHOOK_URL=http://host:port
//!          An HTTP server that answers 200 {} to every request.
//!
//! What arrives during one case becomes that case's `effects` text, which is
//! recorded and compared like stdout (two runs, wildcards, normalizers).
//! Messages are kept in arrival order per kind; Date and Message-ID headers
//! are dropped because every run makes new ones.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Kind = enum { smtp, http };

/// Parses "smtp,http".
pub fn parseKinds(text: []const u8) ?[]const Kind {
    var smtp = false;
    var http = false;
    var it = std.mem.tokenizeAny(u8, text, ", ");
    while (it.next()) |k| {
        if (std.mem.eql(u8, k, "smtp") or std.mem.eql(u8, k, "email")) {
            smtp = true;
        } else if (std.mem.eql(u8, k, "http") or std.mem.eql(u8, k, "webhook")) {
            http = true;
        } else return null;
    }
    if (smtp and http) return &.{ .smtp, .http };
    if (smtp) return &.{.smtp};
    if (http) return &.{.http};
    return null;
}

const gpa = std.heap.smp_allocator;

const Sink = struct {
    kind: Kind,
    server: Io.net.Server,
    port: u16,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    owner: *Sinks,
};

pub const Sinks = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    sinks: std.ArrayList(*Sink) = .empty,
    /// Captured texts by kind, in arrival order (owned by `gpa`).
    smtp: std.ArrayList([]u8) = .empty,
    http: std.ArrayList([]u8) = .empty,

    pub fn start(io: Io, kinds: []const Kind) !*Sinks {
        const s = try gpa.create(Sinks);
        s.* = .{ .io = io };
        errdefer s.stop();
        for (kinds) |k| {
            const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
            const server = try addr.listen(io, .{ .reuse_address = true });
            const sink = try gpa.create(Sink);
            sink.* = .{ .kind = k, .server = server, .port = server.socket.address.getPort(), .owner = s };
            try s.sinks.append(gpa, sink);
            sink.thread = try std.Thread.spawn(.{}, acceptLoop, .{sink});
        }
        return s;
    }

    pub fn portOf(s: *Sinks, k: Kind) ?u16 {
        for (s.sinks.items) |x| if (x.kind == k) return x.port;
        return null;
    }

    /// `KEY=VALUE` entries that point the program at the sinks.
    pub fn env(s: *Sinks, arena: Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (s.portOf(.smtp)) |p| {
            try out.append(arena, "SMTP_HOST=127.0.0.1");
            try out.append(arena, try std.fmt.allocPrint(arena, "SMTP_PORT={d}", .{p}));
            try out.append(arena, try std.fmt.allocPrint(arena, "ZIG_ANYTHING_SMTP=127.0.0.1:{d}", .{p}));
        }
        if (s.portOf(.http)) |p| {
            try out.append(arena, try std.fmt.allocPrint(arena, "WEBHOOK_URL=http://127.0.0.1:{d}", .{p}));
            try out.append(arena, try std.fmt.allocPrint(arena, "ZIG_ANYTHING_WEBHOOK_URL=http://127.0.0.1:{d}", .{p}));
        }
        return out.items;
    }

    fn add(s: *Sinks, k: Kind, text: []u8) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const list = if (k == .smtp) &s.smtp else &s.http;
        list.append(gpa, text) catch gpa.free(text);
    }

    /// The effects captured since the last call, as one text (copied into
    /// `arena`), and clears them. Empty when nothing arrived.
    pub fn take(s: *Sinks, arena: Allocator) ![]const u8 {
        // Give a connection that is still closing a moment to finish.
        (Io.Clock.Duration{ .raw = .fromMilliseconds(20), .clock = .awake }).sleep(s.io) catch {};
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        var aw: Io.Writer.Allocating = .init(arena);
        var n: usize = 0;
        for ([_]*std.ArrayList([]u8){ &s.smtp, &s.http }, [_][]const u8{ "smtp", "http" }) |list, name| {
            for (list.items) |t| {
                n += 1;
                try aw.writer.print("=== effect {d}: {s}\n{s}", .{ n, name, t });
                if (t.len == 0 or t[t.len - 1] != '\n') try aw.writer.writeByte('\n');
                gpa.free(t);
            }
            list.clearRetainingCapacity();
        }
        return aw.written();
    }

    pub fn stop(s: *Sinks) void {
        for (s.sinks.items) |sink| {
            sink.stopping.store(true, .release);
            // Wake the accept call.
            const addr = Io.net.IpAddress.parse("127.0.0.1", sink.port) catch unreachable;
            if (addr.connect(s.io, .{ .mode = .stream })) |st| st.close(s.io) else |_| {}
            if (sink.thread) |t| t.join();
            sink.server.deinit(s.io);
            gpa.destroy(sink);
        }
        s.sinks.deinit(gpa);
        for (s.smtp.items) |t| gpa.free(t);
        for (s.http.items) |t| gpa.free(t);
        s.smtp.deinit(gpa);
        s.http.deinit(gpa);
        gpa.destroy(s);
    }
};

fn acceptLoop(sink: *Sink) void {
    const io = sink.owner.io;
    while (!sink.stopping.load(.acquire)) {
        const stream = sink.server.accept(io) catch continue;
        if (sink.stopping.load(.acquire)) {
            stream.close(io);
            break;
        }
        // One thread per connection: a program may hold one open while it
        // opens another.
        const t = std.Thread.spawn(.{}, serveOne, .{ sink, stream }) catch {
            serveOne(sink, stream);
            continue;
        };
        t.detach();
    }
}

fn serveOne(sink: *Sink, stream: Io.net.Stream) void {
    const io = sink.owner.io;
    defer stream.close(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    switch (sink.kind) {
        .smtp => serveSmtp(arena.allocator(), sink.owner, io, stream) catch {},
        .http => serveHttp(arena.allocator(), sink.owner, io, stream) catch {},
    }
}

fn line(r: *Io.Reader) ![]const u8 {
    const l = try r.takeDelimiterExclusive('\n');
    r.toss(1);
    return std.mem.trimEnd(u8, l, "\r");
}

/// Headers that change on every run.
fn volatileHeader(h: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, h, ':') orelse return false;
    const name = std.mem.trim(u8, h[0..colon], " \t");
    return std.ascii.eqlIgnoreCase(name, "date") or std.ascii.eqlIgnoreCase(name, "message-id");
}

/// Canonical text of one message: envelope, headers without volatile
/// ones, blank line, body; LF line ends.
pub fn smtpText(arena: Allocator, from: []const u8, to: []const []const u8, data: []const u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("from: {s}\nto: {s}\n", .{ from, try std.mem.join(arena, ", ", to) });
    var in_headers = true;
    var skipping = false;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (in_headers) {
            if (l.len == 0) {
                in_headers = false;
                try w.writeByte('\n');
                continue;
            }
            // Folded header lines belong to the header before them.
            if (l[0] == ' ' or l[0] == '\t') {
                if (!skipping) try w.print("{s}\n", .{l});
                continue;
            }
            skipping = volatileHeader(l);
            if (!skipping) try w.print("{s}\n", .{l});
            continue;
        }
        try w.print("{s}\n", .{l});
    }
    var out = aw.written();
    // The DATA terminator leaves one trailing newline from the split.
    while (out.len > 0 and out[out.len - 1] == '\n' and out.len > 1 and out[out.len - 2] == '\n') out = out[0 .. out.len - 1];
    return gpa.dupe(u8, out);
}

fn serveSmtp(arena: Allocator, s: *Sinks, io: Io, stream: Io.net.Stream) !void {
    var rbuf: [16384]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const r = &sr.interface;
    var wbuf: [1024]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    const w = &sw.interface;
    try w.writeAll("220 zig-anything ESMTP sink\r\n");
    try w.flush();
    var from: []const u8 = "";
    var to: std.ArrayList([]const u8) = .empty;
    while (true) {
        const l = line(r) catch return;
        const up = try std.ascii.allocUpperString(arena, l);
        if (std.mem.startsWith(u8, up, "EHLO")) {
            try w.writeAll("250-zig-anything\r\n250-8BITMIME\r\n250 AUTH PLAIN LOGIN\r\n");
        } else if (std.mem.startsWith(u8, up, "HELO")) {
            try w.writeAll("250 zig-anything\r\n");
        } else if (std.mem.startsWith(u8, up, "MAIL FROM:")) {
            from = try arena.dupe(u8, std.mem.trim(u8, l["MAIL FROM:".len..], " "));
            to.clearRetainingCapacity();
            try w.writeAll("250 OK\r\n");
        } else if (std.mem.startsWith(u8, up, "RCPT TO:")) {
            try to.append(arena, try arena.dupe(u8, std.mem.trim(u8, l["RCPT TO:".len..], " ")));
            try w.writeAll("250 OK\r\n");
        } else if (std.mem.eql(u8, up, "DATA")) {
            try w.writeAll("354 end with <CRLF>.<CRLF>\r\n");
            try w.flush();
            var data: std.ArrayList(u8) = .empty;
            while (true) {
                const d = line(r) catch return;
                if (std.mem.eql(u8, d, ".")) break;
                // Dot-stuffing: a leading ".." stands for ".".
                try data.appendSlice(arena, if (std.mem.startsWith(u8, d, "..")) d[1..] else d);
                try data.append(arena, '\n');
            }
            s.add(.smtp, try smtpText(arena, from, to.items, data.items));
            try w.writeAll("250 OK queued\r\n");
        } else if (std.mem.startsWith(u8, up, "AUTH")) {
            try w.writeAll("235 OK\r\n");
        } else if (std.mem.eql(u8, up, "RSET") or std.mem.eql(u8, up, "NOOP")) {
            try w.writeAll("250 OK\r\n");
        } else if (std.mem.eql(u8, up, "QUIT")) {
            try w.writeAll("221 bye\r\n");
            try w.flush();
            return;
        } else if (std.mem.startsWith(u8, up, "STARTTLS")) {
            try w.writeAll("454 TLS not available\r\n");
        } else {
            try w.writeAll("502 not implemented\r\n");
        }
        try w.flush();
    }
}

fn serveHttp(arena: Allocator, s: *Sinks, io: Io, stream: Io.net.Stream) !void {
    var rbuf: [16384]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const r = &sr.interface;
    const request_line = try line(r);
    var content_length: usize = 0;
    var content_type: []const u8 = "";
    while (true) {
        const h = try line(r);
        if (h.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse continue;
        const name = std.mem.trim(u8, h[0..colon], " ");
        const val = std.mem.trim(u8, h[colon + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) content_length = std.fmt.parseInt(usize, val, 10) catch 0;
        if (std.ascii.eqlIgnoreCase(name, "content-type")) content_type = try arena.dupe(u8, val);
    }
    const body = try r.readAlloc(arena, content_length);
    var parts = std.mem.tokenizeScalar(u8, request_line, ' ');
    const method = parts.next() orelse "";
    const target = parts.next() orelse "";
    s.add(.http, try std.fmt.allocPrint(gpa, "{s} {s}\ncontent-type: {s}\n\n{s}", .{ method, target, content_type, body }));
    var wbuf: [512]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
    try sw.interface.flush();
}

/// "smtp 2, http 1": how many effects of each kind a text holds.
pub fn counts(arena: Allocator, text: []const u8) ![]const u8 {
    var smtp: usize = 0;
    var http: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (!std.mem.startsWith(u8, l, "=== effect ")) continue;
        if (std.mem.endsWith(u8, l, ": smtp")) smtp += 1;
        if (std.mem.endsWith(u8, l, ": http")) http += 1;
    }
    return std.fmt.allocPrint(arena, "smtp {d}, http {d}", .{ smtp, http });
}

test "effect kinds" {
    try std.testing.expectEqual(@as(usize, 2), parseKinds("smtp,http").?.len);
    try std.testing.expectEqual(Kind.http, parseKinds("webhook").?[0]);
    try std.testing.expect(parseKinds("ftp") == null);
}

test "smtp text drops volatile headers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = try smtpText(arena.allocator(), "<a@x>", &.{"<b@y>"}, "Subject: hi\r\nDate: Mon, 1 Jan\r\nMessage-ID: <1@x>\r\n\r\nhello\r\n");
    defer gpa.free(t);
    try std.testing.expectEqualStrings("from: <a@x>\nto: <b@y>\nSubject: hi\n\nhello\n", t);
}
