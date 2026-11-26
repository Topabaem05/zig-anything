//! PHP units: the extension for typed calls (za_<unit>), built after the
//! port with `zig cc` against the headers `php-config` gives. PHP loads it
//! from `-d extension=<path>` (the driver passes it) or a php.ini line; a
//! script cannot load it by path. Without it the wrapper keeps the JSON
//! path: the extension is an optimization, never required.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const unit_mod = @import("unit.zig");
const Unit = unit_mod.Unit;
const unitcmd = @import("unitcmd.zig");
const scaffold = @import("scaffold.zig");
const exec = @import("exec.zig");
const Ctx = unitcmd.Ctx;

const za_php_c = @embedFile("lang/php/za_php.c");

/// Where the unit's extension goes (next to the port library).
pub fn extensionPath(ctx: Ctx, u: Unit) ![]const u8 {
    const lib_dir = std.fs.path.dirname(try scaffold.libPath(ctx.arena, u, .native)).?;
    return std.fmt.allocPrint(ctx.arena, "{s}/za_{s}.so", .{ lib_dir, u.name });
}

pub fn afterBuild(ctx: Ctx, u: Unit) !void {
    const cfg = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ "php-config", "--includes" } }) catch {
        try ctx.err.writeAll("note: no php-config on PATH; the PHP wrapper keeps the JSON path\n");
        return;
    };
    if (!cfg.ok()) {
        try ctx.err.writeAll("note: php-config failed; the PHP wrapper keeps the JSON path\n");
        return;
    }
    const src = try std.fs.path.join(ctx.arena, &.{ u.port_dir, "php", "za_php.c" });
    try Io.Dir.cwd().createDirPath(ctx.io, std.fs.path.dirname(src).?);
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = src, .data = try std.mem.replaceOwned(u8, ctx.arena, za_php_c, "__UNIT__", u.name) });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{ unitcmd.zigExe(ctx.env), "cc", "-shared", "-fPIC", "-O2" });
    var it = std.mem.tokenizeAny(u8, cfg.stdout, " \t\r\n");
    while (it.next()) |inc| try argv.append(ctx.arena, inc);
    // PHP's symbols come from the process that loads the extension.
    if (builtin.os.tag == .macos) try argv.appendSlice(ctx.arena, &.{ "-undefined", "dynamic_lookup" });
    try argv.appendSlice(ctx.arena, &.{ src, "-o", try extensionPath(ctx, u) });
    const r = try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = argv.items });
    if (!r.ok()) try ctx.err.print("note: the PHP extension did not build; the wrapper keeps the JSON path\n{s}\n", .{r.stderr});
}
