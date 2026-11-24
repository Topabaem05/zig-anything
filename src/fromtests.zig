//! `record <unit> --from-tests -- <test command>`: runs the original's own
//! test suite with a tracer and turns every distinct call of a ported
//! function into a recording input (next to the generated ones).
//!
//!   Python  sitecustomize.py on PYTHONPATH wraps the functions when the
//!           unit's source file is imported (pytest, unittest, scripts)
//!   Ruby    RUBYOPT=-r<tracer>: a TracePoint on calls in the source file
//!   Node    NODE_OPTIONS=--import <tracer>: a module hook rebinds the
//!           exported `function`s of the source (node --test, scripts)
//!
//! Only the arguments are kept: `record` runs the original on them again,
//! twice, like any other input. Calls whose arguments have no exact codec
//! form (objects, functions) are skipped.

const std = @import("std");
const Io = std.Io;
const exec = @import("exec.zig");
const lang_mod = @import("lang.zig");
const Lang = lang_mod.Lang;
const unit_mod = @import("unit.zig");
const Unit = unit_mod.Unit;
const unitcmd = @import("unitcmd.zig");
const Ctx = unitcmd.Ctx;

const py_codec = @embedFile("lang/python/codec.py");
const rb_codec = @embedFile("lang/ruby/codec.rb");
const js_codec = @embedFile("lang/js/codec.mjs");
const py_tracer = @embedFile("lang/trace/sitecustomize.py");
const rb_tracer = @embedFile("lang/trace/trace.rb");
const js_register = @embedFile("lang/trace/trace_register.mjs");
const js_hooks = @embedFile("lang/trace/trace_hooks.mjs");

pub fn supported(l: Lang) bool {
    return l == .python or l == .ruby or l == .js;
}

fn prepend(ctx: Ctx, name: []const u8, value: []const u8, sep: []const u8) ![]const u8 {
    const old = ctx.env.get(name) orelse "";
    if (old.len == 0) return value;
    return std.fmt.allocPrint(ctx.arena, "{s}{s}{s}", .{ value, sep, old });
}

/// Runs `command` with the tracer and returns the traced input lines
/// (`{"fn":..,"args":[..]}`, distinct, in first-call order).
pub fn trace(ctx: Ctx, u: Unit, l: Lang, command: []const []const u8) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const dir = try std.fs.path.join(ctx.arena, &.{ unit_mod.root_dir, ".cache", "trace", u.name });
    cwd.deleteTree(ctx.io, dir) catch {};
    try cwd.createDirPath(ctx.io, dir);
    const abs = try cwd.realPathFileAlloc(ctx.io, dir, ctx.arena);
    const out = try std.fs.path.join(ctx.arena, &.{ abs, "calls.jsonl" });
    try cwd.writeFile(ctx.io, .{ .sub_path = out, .data = "" });

    var funcs: std.ArrayList(u8) = .empty;
    for (u.functions, 0..) |f, i| {
        if (i > 0) try funcs.append(ctx.arena, ',');
        try funcs.appendSlice(ctx.arena, f.name);
    }
    var env: std.ArrayList([2][]const u8) = .empty;
    try env.appendSlice(ctx.arena, &.{
        .{ "ZIG_ANYTHING_TRACE_OUT", out },
        .{ "ZIG_ANYTHING_TRACE_SOURCE", try cwd.realPathFileAlloc(ctx.io, u.source, ctx.arena) },
        .{ "ZIG_ANYTHING_TRACE_FUNCS", funcs.items },
    });
    switch (l) {
        .python => {
            try cwd.writeFile(ctx.io, .{ .sub_path = try std.fs.path.join(ctx.arena, &.{ abs, "sitecustomize.py" }), .data = try std.mem.concat(ctx.arena, u8, &.{ py_codec, "\n", py_tracer }) });
            try env.append(ctx.arena, .{ "PYTHONPATH", try prepend(ctx, "PYTHONPATH", abs, ":") });
        },
        .ruby => {
            const p = try std.fs.path.join(ctx.arena, &.{ abs, "za_trace.rb" });
            try cwd.writeFile(ctx.io, .{ .sub_path = p, .data = try std.mem.concat(ctx.arena, u8, &.{ rb_codec, "\n", rb_tracer }) });
            try env.append(ctx.arena, .{ "RUBYOPT", try prepend(ctx, "RUBYOPT", try std.fmt.allocPrint(ctx.arena, "-r{s}", .{p}), " ") });
        },
        .js => {
            const p = try std.fs.path.join(ctx.arena, &.{ abs, "trace_register.mjs" });
            try cwd.writeFile(ctx.io, .{ .sub_path = p, .data = try std.mem.concat(ctx.arena, u8, &.{ js_codec, "\n", js_register }) });
            try cwd.writeFile(ctx.io, .{ .sub_path = try std.fs.path.join(ctx.arena, &.{ abs, "trace_hooks.mjs" }), .data = js_hooks });
            try env.append(ctx.arena, .{ "NODE_OPTIONS", try prepend(ctx, "NODE_OPTIONS", try std.fmt.allocPrint(ctx.arena, "--import {s}", .{p}), " ") });
        },
        else => {
            try ctx.err.print("error: --from-tests supports Python, Ruby and JS units, not {s}\n", .{@tagName(l)});
            return error.Reported;
        },
    }
    const r = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = command, .env = env.items }) catch |e| switch (e) {
        error.CommandNotFound => {
            try ctx.err.print("error: cannot run {s}\n", .{command[0]});
            return error.Reported;
        },
        else => return e,
    };
    if (!r.ok()) {
        // Failing tests still made calls; keep them, but say so.
        const tail = r.stdout[r.stdout.len -| 800..];
        try ctx.err.print("warning: the test command did not pass; recording the calls it made anyway\n{s}{s}\n", .{ tail, r.stderr[r.stderr.len -| 800..] });
    }
    // Merge per-process files: tracers in child processes append to the
    // same file; keep the first copy of each line.
    const text = try cwd.readFileAlloc(ctx.io, out, ctx.arena, .limited(512 << 20));
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const gop = try seen.getOrPut(ctx.arena, line);
        if (gop.found_existing) continue;
        try aw.writer.print("{s}\n", .{line});
    }
    return aw.written();
}

/// Splits `args` at `--`: options before, command after (null without `--`).
pub fn splitDashDash(args: []const []const u8) struct { opts: []const []const u8, command: ?[]const []const u8 } {
    for (args, 0..) |a, i| if (std.mem.eql(u8, a, "--")) return .{ .opts = args[0..i], .command = args[i + 1 ..] };
    return .{ .opts = args, .command = null };
}
