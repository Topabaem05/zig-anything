//! Placeholder: filled in at ZA-M10.
const std = @import("std");
const unitcmd = @import("unitcmd.zig");
pub fn driverArgv(ctx: unitcmd.Ctx, u: @import("unit.zig").Unit) ![]const []const u8 {
    _ = ctx;
    _ = u;
    return error.NotImplemented;
}
pub fn analyze(ctx: unitcmd.Ctx, source: []const u8) ![]const u8 {
    _ = ctx;
    _ = source;
    return error.NotImplemented;
}
pub fn writeDriver(ctx: unitcmd.Ctx, u: @import("unit.zig").Unit) !void {
    _ = ctx;
    _ = u;
}
pub fn afterBuild(ctx: unitcmd.Ctx, u: @import("unit.zig").Unit) !void {
    _ = ctx;
    _ = u;
}
