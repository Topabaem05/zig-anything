//! `zig-anything package <unit>`: an installable package of a verified port.
//!
//!   Python: dist/<name>/ with pyproject.toml and the package <unit>_zig
//!           (wrapper, built library, and the original as the fallback).
//!   JS:     dist/<name>/ with package.json, index.mjs, the .wasm module and
//!           Node-API addons in napi/<platform>-<arch>/ (--napi: the host's
//!           by default, "all", "none" or a list; others use the wasm module).
//! The package needs a passing diff (or --force). Other languages already
//! ship as source: C links lib<unit>, Go imports zigport, Java uses ZigPort.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const lang_mod = @import("lang.zig");
const scaffold = @import("scaffold.zig");
const unitcmd = @import("unitcmd.zig");
const Ctx = unitcmd.Ctx;
const builtin = @import("builtin");

/// Node platforms the Node-API addon can be built for, and their zig
/// targets. Windows addons link against node.lib, which zig does not
/// have: Windows uses the wasm module.
const napi_platforms = [_]struct { node: []const u8, triple: []const u8, ext: []const u8 }{
    .{ .node = "darwin-arm64", .triple = "aarch64-macos", .ext = ".dylib" },
    .{ .node = "darwin-x64", .triple = "x86_64-macos", .ext = ".dylib" },
    .{ .node = "linux-x64", .triple = "x86_64-linux-gnu", .ext = ".so" },
    .{ .node = "linux-arm64", .triple = "aarch64-linux-gnu", .ext = ".so" },
};

/// The Node platform name of the machine running zig-anything, or null.
fn hostNapi() ?[]const u8 {
    const os = switch (builtin.os.tag) {
        .macos => "darwin",
        .linux => "linux",
        else => return null,
    };
    const arch = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => return null,
    };
    return os ++ "-" ++ arch;
}

/// package --dry-run: the files that would be written, nothing written.
var dry_run: ?*std.ArrayList([]const u8) = null;

fn write(ctx: Ctx, path: []const u8, data: []const u8) !void {
    if (dry_run) |list| {
        try list.append(ctx.arena, path);
        return;
    }
    if (std.fs.path.dirname(path)) |d| try Io.Dir.cwd().createDirPath(ctx.io, d);
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data });
}

fn copy(ctx: Ctx, from: []const u8, to: []const u8) !void {
    if (dry_run) |list| {
        try list.append(ctx.arena, to);
        return;
    }
    const data = try Io.Dir.cwd().readFileAlloc(ctx.io, from, ctx.arena, .limited(512 << 20));
    try write(ctx, to, data);
}

pub fn cmdPackage(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try unitcmd.parseArgs(ctx, args, &.{ "out", "name", "version", "cpu", "napi" }, &.{ "force", "no-build", "dry-run" });
    var would: std.ArrayList([]const u8) = .empty;
    dry_run = if (a.has("dry-run")) &would else null;
    defer if (dry_run != null) {
        dry_run = null;
        ctx.out.print("dry run: would write {d} file(s):\n", .{would.items.len}) catch {};
        for (would.items) |p| ctx.out.print("  {s}\n", .{p}) catch {};
    };
    if (a.positional.len != 1) return error.Usage;
    const lu = try unitcmd.loadUnit(ctx, a.positional[0]);
    const u = lu.unit;
    if (lu.lang != .python and lu.lang != .js) {
        try ctx.err.print("error: package makes Python and JS packages. For {s} units use {s} (and the library {s}).\n", .{ @tagName(lu.lang), u.wrapper, try scaffold.libPath(ctx.arena, u, lu.lang.target()) });
        return 2;
    }
    if (!a.has("force") and !try unitcmd.lastDiffPassed(ctx, u, lu.paths.diff)) {
        try ctx.err.print("error: the last diff of {s} did not pass (or is out of date). Run `zig-anything diff {s}`, or pass --force.\n", .{ u.name, u.name });
        return 1;
    }
    // A package runs on other machines: build for the baseline CPU unless
    // unit.json or --cpu says otherwise.
    var bu = u;
    bu.cpu = a.get("cpu") orelse u.cpu orelse "baseline";
    if (lu.lang.target() == .native and std.mem.eql(u8, bu.cpu.?, "native")) {
        try ctx.err.writeAll("warning: cpu \"native\" builds for this machine only; the package may crash on older CPUs\n");
    }
    if (!a.has("no-build") and !a.has("dry-run") and !try unitcmd.buildPort(ctx, bu, lu.lang, unitcmd.optimizeFor(u, "ReleaseSafe"))) return 1;
    const version = a.get("version") orelse "0.1.0";
    const pkg_name = a.get("name") orelse try std.fmt.allocPrint(ctx.arena, "{s}-zig", .{u.name});
    const out = a.get("out") orelse try std.fs.path.join(ctx.arena, &.{ "dist", pkg_name });
    const lib = try scaffold.libPath(ctx.arena, u, lu.lang.target());
    const j = struct {
        fn p(x: Allocator, parts: []const []const u8) ![]const u8 {
            return std.fs.path.join(x, parts);
        }
    }.p;

    switch (lu.lang) {
        .python => {
            const mod = try std.fmt.allocPrint(ctx.arena, "{s}_zig", .{u.name});
            const pkg_dir = try j(ctx.arena, &.{ out, mod });
            var pu = u;
            pu.wrapper = try j(ctx.arena, &.{ pkg_dir, "__init__.py" });
            pu.source = try j(ctx.arena, &.{ pkg_dir, "_original.py" });
            try copy(ctx, u.source, pu.source);
            try copy(ctx, lib, try j(ctx.arena, &.{ pkg_dir, std.fs.path.basename(lib) }));
            try lang_mod.writeWrapperWith(ctx.arena, ctx.io, ctx.env, lu.lang, pu, pkg_dir);
            try write(ctx, try j(ctx.arena, &.{ out, "pyproject.toml" }), try std.fmt.allocPrint(ctx.arena,
                \\[build-system]
                \\requires = ["setuptools>=61"]
                \\build-backend = "setuptools.build_meta"
                \\
                \\[project]
                \\name = "{[n]s}"
                \\version = "{[v]s}"
                \\description = "Zig port of {[s]s}, checked against the original by zig-anything"
                \\requires-python = ">=3.9"
                \\
                \\[tool.setuptools]
                \\packages = ["{[m]s}"]
                \\
                \\[tool.setuptools.package-data]
                \\"{[m]s}" = ["*.so", "*.dylib", "*.dll"]
                \\
            , .{ .n = pkg_name, .v = version, .s = u.source, .m = mod }));
            try write(ctx, try j(ctx.arena, &.{ out, "README.md" }), try std.fmt.allocPrint(ctx.arena,
                \\# {[n]s}
                \\
                \\Zig port of `{[s]s}` built by zig-anything. Import `{[m]s}` instead of the
                \\original module; the functions have the same names and behavior. If the
                \\native library cannot load, calls fall back to the bundled original.
                \\
                \\The library in this folder is built for the machine that ran
                \\`zig-anything package`. Build again for other platforms.
                \\
            , .{ .n = pkg_name, .s = u.source, .m = mod }));
            try ctx.out.print("packaged {s} in {s} (pip install {s})\n", .{ mod, out, out });
        },
        .js => {
            var pu = u;
            pu.wrapper = try j(ctx.arena, &.{ out, "index.mjs" });
            try copy(ctx, lib, try j(ctx.arena, &.{ out, std.fs.path.basename(lib) }));
            const addons = try packageNapi(ctx, u, a.get("napi"), out, !a.has("no-build") and !a.has("dry-run"));
            if (addons == null) return 1;
            try lang_mod.writeWrapperWith(ctx.arena, ctx.io, ctx.env, lu.lang, pu, out);
            try write(ctx, try j(ctx.arena, &.{ out, "package.json" }), try std.fmt.allocPrint(ctx.arena,
                \\{{
                \\  "name": "{[n]s}",
                \\  "version": "{[v]s}",
                \\  "description": "Zig port of {[s]s} ({[k]s}), checked against the original by zig-anything",
                \\  "type": "module",
                \\  "main": "index.mjs",
                \\  "exports": {{ ".": "./index.mjs" }},
                \\  "files": ["index.mjs", "{[w]s}"{[f]s}],
                \\  "engines": {{ "node": ">=18" }}
                \\}}
                \\
            , .{
                .n = pkg_name,
                .v = version,
                .s = u.source,
                .w = std.fs.path.basename(lib),
                .k = if (addons.?.len > 0) try std.fmt.allocPrint(ctx.arena, "Node-API for {s}, WebAssembly elsewhere", .{addons.?}) else "WebAssembly",
                .f = if (addons.?.len > 0) ", \"napi\"" else "",
            }));
            if (addons.?.len > 0) {
                try ctx.out.print("packaged {s} in {s} with Node-API addons for {s} (npm install {s})\n", .{ pkg_name, out, addons.?, out });
            } else try ctx.out.print("packaged {s} in {s} (npm install {s})\n", .{ pkg_name, out, out });
        },
        else => unreachable,
    }
    return 0;
}

/// Copies (and with `build`, first builds) the Node-API addons that
/// --napi asks for into <out>/napi/<platform>-<arch>/. Returns the
/// platforms as text ("" for none), or null after an error.
fn packageNapi(ctx: Ctx, u: @import("unit.zig").Unit, want_opt: ?[]const u8, out: []const u8, build: bool) !?[]const u8 {
    const want = want_opt orelse (hostNapi() orelse "none");
    if (std.mem.eql(u8, want, "none")) return "";
    if (!try unitcmd.hasNapiOptions(ctx, u)) {
        try ctx.err.print("warning: {s}/build.zig is from an older zig-anything; run `zig-anything refresh {s}` to package Node-API addons (this package uses the wasm module only)\n", .{ u.port_dir, u.name });
        return "";
    }
    var names: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, want, ',');
    while (it.next()) |raw| {
        const name = std.mem.trim(u8, raw, " ");
        if (std.mem.eql(u8, name, "all")) {
            for (napi_platforms) |p| try names.append(ctx.arena, p.node);
            continue;
        }
        if (std.mem.eql(u8, name, "host")) {
            try names.append(ctx.arena, hostNapi() orelse continue);
            continue;
        }
        try names.append(ctx.arena, name);
    }
    var done: std.ArrayList(u8) = .empty;
    for (names.items, 0..) |name, i| {
        const seen = for (names.items[0..i]) |prev| {
            if (std.mem.eql(u8, prev, name)) break true;
        } else false;
        if (seen) continue;
        const p = for (napi_platforms) |p| {
            if (std.mem.eql(u8, p.node, name)) break p;
        } else {
            if (std.mem.startsWith(u8, name, "win32")) {
                try ctx.err.print("error: --napi {s}: Windows addons need node.lib, which zig cannot link; Windows uses the wasm module\n", .{name});
            } else try ctx.err.print("error: --napi {s}: unknown platform (use darwin-arm64, darwin-x64, linux-x64, linux-arm64, host, all or none)\n", .{name});
            return null;
        };
        const file = try std.fmt.allocPrint(ctx.arena, "lib{s}_napi{s}", .{ u.lib_base, p.ext });
        const is_host = if (hostNapi()) |h| std.mem.eql(u8, h, p.node) else false;
        // The host's addon is the one `build` made (with -Dnapi-cpu);
        // the others are built into zig-out/napi-<platform>.
        const prefix = if (is_host) "zig-out" else try std.fmt.allocPrint(ctx.arena, "zig-out/napi-{s}", .{p.node});
        // A CPU model names one architecture: other platforms get baseline.
        if (build and !is_host and !try unitcmd.buildNapi(ctx, u, unitcmd.optimizeFor(u, "ReleaseSafe"), p.triple, "baseline", prefix)) return null;
        const from = try std.fs.path.join(ctx.arena, &.{ u.port_dir, prefix, "lib", file });
        if (dry_run == null) {
            Io.Dir.cwd().access(ctx.io, from, .{}) catch {
                try ctx.err.print("error: {s} is missing (run without --no-build)\n", .{from});
                return null;
            };
        }
        try copy(ctx, from, try std.fs.path.join(ctx.arena, &.{ out, "napi", p.node, file }));
        if (done.items.len > 0) try done.appendSlice(ctx.arena, ", ");
        try done.appendSlice(ctx.arena, p.node);
    }
    return done.items;
}
