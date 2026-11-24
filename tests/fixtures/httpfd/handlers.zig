//! Handlers of the HTTP front door.
const std = @import("std");
const app = @import("app.zig");

pub fn @"GET /health"(ctx: *app.Ctx, req: app.Request) !app.Response {
    _ = ctx;
    _ = req;
    return .{ .content_type = "text/plain", .body = "ok" };
}

pub fn @"GET /square"(ctx: *app.Ctx, req: app.Request) !app.Response {
    const n = try std.fmt.parseInt(i64, req.query["n=".len..], 10);
    return .{ .content_type = "application/json", .body = try std.fmt.allocPrint(ctx.arena, "{{\"n\": {d}, \"square\": {d}}}", .{ n, n * n }) };
}

pub fn @"GET /nope"(ctx: *app.Ctx, req: app.Request) !app.Response {
    _ = ctx;
    _ = req;
    return .{ .status = 404, .content_type = "text/plain", .body = "missing" };
}

pub fn @"POST /echo"(ctx: *app.Ctx, req: app.Request) !app.Response {
    var aw: std.Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(.{ .echo = req.body }, .{}, &aw.writer);
    // json.dumps writes ", " and ": " separators.
    const text = try std.mem.replaceOwned(u8, ctx.arena, aw.written(), "\":", "\": ");
    return .{ .status = 201, .content_type = "application/json", .body = text };
}
