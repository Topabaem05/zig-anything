//! Ruby units: the C extension for typed calls (za_rb_<unit>), built after
//! the port with `zig cc` against the headers of the `ruby` on PATH. Without
//! them (or when the build fails) the wrapper keeps the JSON path: the
//! extension is an optimization, never required.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const unit_mod = @import("unit.zig");
const Unit = unit_mod.Unit;
const unitcmd = @import("unitcmd.zig");
const scaffold = @import("scaffold.zig");
const exec = @import("exec.zig");
const Ctx = unitcmd.Ctx;

const za_rb_c = @embedFile("lang/ruby/za_rb.c");

pub fn afterBuild(ctx: Ctx, u: Unit) !void {
    const cfg = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ "ruby", "-rrbconfig", "-e", "print RbConfig::CONFIG.values_at('rubyhdrdir', 'rubyarchhdrdir', 'DLEXT').join(10.chr)" } }) catch {
        try ctx.err.writeAll("note: no ruby on PATH; the Ruby wrapper keeps the JSON path\n");
        return;
    };
    var it = std.mem.splitScalar(u8, cfg.stdout, '\n');
    const hdr = it.next() orelse "";
    const arch = it.next() orelse "";
    const dlext = it.next() orelse "";
    if (!cfg.ok() or hdr.len == 0 or dlext.len == 0) {
        try ctx.err.writeAll("note: ruby gave no header folders; the Ruby wrapper keeps the JSON path\n");
        return;
    }
    if (Io.Dir.cwd().statFile(ctx.io, try std.fs.path.join(ctx.arena, &.{ hdr, "ruby.h" }), .{})) |_| {} else |_| {
        try ctx.err.print("note: no Ruby headers in {s}; the Ruby wrapper keeps the JSON path\n", .{hdr});
        return;
    }
    const src = try std.fs.path.join(ctx.arena, &.{ u.port_dir, "ruby", "za_rb.c" });
    try Io.Dir.cwd().createDirPath(ctx.io, std.fs.path.dirname(src).?);
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = src, .data = try std.mem.replaceOwned(u8, ctx.arena, za_rb_c, "__UNIT__", u.name) });
    const lib_dir = std.fs.path.dirname(try scaffold.libPath(ctx.arena, u, .native)).?;
    const out = try std.fmt.allocPrint(ctx.arena, "{s}/za_rb_{s}.{s}", .{ lib_dir, u.name, dlext });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{ unitcmd.zigExe(ctx.env), "cc", "-shared", "-fPIC", "-O2", "-Wno-compound-token-split-by-macro", try std.fmt.allocPrint(ctx.arena, "-I{s}", .{hdr}) });
    if (arch.len > 0) try argv.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "-I{s}", .{arch}));
    // Ruby's symbols come from the process that loads the extension.
    if (builtin.os.tag == .macos) try argv.appendSlice(ctx.arena, &.{ "-undefined", "dynamic_lookup" });
    try argv.appendSlice(ctx.arena, &.{ src, "-o", out });
    const r = try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = argv.items });
    if (!r.ok()) try ctx.err.print("note: the Ruby C extension did not build; the wrapper keeps the JSON path\n{s}\n", .{r.stderr});
}
