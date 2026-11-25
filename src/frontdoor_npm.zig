//! `zig-anything app package`: an npm package of a CLI front door.
//!
//!   dist/<name>/package.json          "bin": {<bin>: "bin/<bin>.js"}
//!   dist/<name>/bin/<bin>.js          the shim: runs native/<platform>-<arch>/<bin>
//!   dist/<name>/native/<plat>/<bin>   the front door built for each platform
//!   dist/<name>/original/...          the original's files (the fallback)
//!   dist/<name>/zig-anything.json     what the shim runs
//!
//! The front door answers the wired subcommands and runs the original for
//! the rest; the shim tells it where the original is (ZIG_ANYTHING_ORIGINAL).
//! A platform without a build runs the original directly. No install
//! script, so the package works with `npm install --ignore-scripts`.
//! The original is the files of the recorded command (default), an npm
//! package (`--original SPEC`: `npm pack SPEC`, unpacked into
//! original/package/, its dependencies ours; not a dependency itself, whose
//! command of the same name would take the place of this one), or nothing
//! (`--no-fallback`; with `--lifted` the lifted program has no fallback).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const frontdoor = @import("frontdoor.zig");
const unitcmd = @import("unitcmd.zig");
const exec = @import("exec.zig");
const Ctx = unitcmd.Ctx;

/// Node platforms the front door is built for, and their zig targets.
/// Linux builds are static (musl), so they run on any distribution.
pub const platforms = [_]struct { node: []const u8, triple: []const u8, exe: []const u8 }{
    .{ .node = "darwin-arm64", .triple = "aarch64-macos", .exe = "" },
    .{ .node = "darwin-x64", .triple = "x86_64-macos", .exe = "" },
    .{ .node = "linux-x64", .triple = "x86_64-linux-musl", .exe = "" },
    .{ .node = "linux-arm64", .triple = "aarch64-linux-musl", .exe = "" },
    .{ .node = "win32-x64", .triple = "x86_64-windows", .exe = ".exe" },
    .{ .node = "win32-arm64", .triple = "aarch64-windows", .exe = ".exe" },
};

fn hostPlatform() ?[]const u8 {
    const builtin = @import("builtin");
    const os = switch (builtin.os.tag) {
        .macos => "darwin",
        .linux => "linux",
        .windows => "win32",
        else => return null,
    };
    const arch = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => return null,
    };
    return os ++ "-" ++ arch;
}

fn platformIndex(node: []const u8) ?usize {
    for (platforms, 0..) |p, i| if (std.mem.eql(u8, p.node, node)) return i;
    return null;
}

/// The platforms of --platforms: "host" (default), "all", "none" or a
/// comma-separated list.
fn pickPlatforms(ctx: Ctx, spec: []const u8) !?[]const usize {
    var list: std.ArrayList(usize) = .empty;
    if (std.mem.eql(u8, spec, "none")) return list.items;
    if (std.mem.eql(u8, spec, "all")) {
        for (0..platforms.len) |i| try list.append(ctx.arena, i);
        return list.items;
    }
    var it = std.mem.tokenizeAny(u8, spec, ", ");
    while (it.next()) |name| {
        const n = if (std.mem.eql(u8, name, "host")) hostPlatform() orelse {
            try ctx.err.writeAll("error: this machine is not one of the platforms a package has; name them with --platforms\n");
            return null;
        } else name;
        const i = platformIndex(n) orelse {
            try ctx.err.print("error: unknown platform {s}; known: host, all, none", .{n});
            for (platforms) |p| try ctx.err.print(", {s}", .{p.node});
            try ctx.err.writeAll("\n");
            return null;
        };
        if (std.mem.indexOfScalar(usize, list.items, i) == null) try list.append(ctx.arena, i);
    }
    return list.items;
}

/// An element of the original's command in zig-anything.json: a literal,
/// a file of the package, or node itself.
const Arg = union(enum) { literal: []const u8, pkg: []const u8, node };

const Original = union(enum) {
    files: []const Arg,
    /// The unpacked package's name and its "dependencies" (JSON object text, or null).
    npm: struct { name: []const u8, deps: ?[]const u8 },
    none,
};

var dry_run: ?*std.ArrayList([]const u8) = null;

fn write(ctx: Ctx, path: []const u8, data: []const u8, executable: bool) !void {
    if (dry_run) |l| return l.append(ctx.arena, path);
    if (std.fs.path.dirname(path)) |d| try Io.Dir.cwd().createDirPath(ctx.io, d);
    try Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = path,
        .data = data,
        .flags = .{ .permissions = if (executable) .executable_file else .default_file },
    });
}

fn copyFile(ctx: Ctx, from: []const u8, to: []const u8, executable: bool) !void {
    if (dry_run) |l| return l.append(ctx.arena, to);
    const data = try Io.Dir.cwd().readFileAlloc(ctx.io, from, ctx.arena, .limited(1 << 30));
    try write(ctx, to, data, executable);
}

fn isNode(path: []const u8) bool {
    const b = std.fs.path.basename(path);
    return std.mem.eql(u8, b, "node") or std.mem.eql(u8, b, "nodejs") or std.mem.eql(u8, b, "node.exe");
}

/// True for a relative path that stays inside this folder.
fn insideRel(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

/// The original's command for the package: files under this folder are
/// copied to original/, an interpreter outside it is looked up on PATH
/// (by its name) or is node itself. Null after an error message.
fn filesOriginal(ctx: Ctx, fd: frontdoor.FrontDoor, out: []const u8) !?[]const Arg {
    const cwd_real = try Io.Dir.cwd().realPathFileAlloc(ctx.io, ".", ctx.arena);
    var argv: std.ArrayList(Arg) = .empty;
    for (fd.original, 0..) |arg, i| {
        const is_file = std.fs.path.isAbsolute(arg) and if (Io.Dir.cwd().statFile(ctx.io, arg, .{})) |st| st.kind == .file else |_| false;
        if (is_file) {
            if (std.mem.startsWith(u8, arg, cwd_real) and arg.len > cwd_real.len + 1 and std.fs.path.isSep(arg[cwd_real.len])) {
                const rel = arg[cwd_real.len + 1 ..];
                const dest = try std.fs.path.join(ctx.arena, &.{ "original", rel });
                try copyFile(ctx, arg, try std.fs.path.join(ctx.arena, &.{ out, dest }), i == 0);
                try argv.append(ctx.arena, .{ .pkg = try std.mem.replaceOwned(u8, ctx.arena, dest, "\\", "/") });
                continue;
            }
            if (i == 0) {
                try argv.append(ctx.arena, if (isNode(arg)) .node else .{ .literal = std.fs.path.basename(arg) });
                continue;
            }
            try ctx.err.print("error: {s} (in the original command) is outside this folder: the package cannot carry it. Use --original SPEC for an npm package, or --no-fallback.\n", .{arg});
            return null;
        }
        if (i == 0 and isNode(arg)) {
            try argv.append(ctx.arena, .node);
            continue;
        }
        try argv.append(ctx.arena, .{ .literal = arg });
    }
    return argv.items;
}

/// Copies --include paths (files or folders, relative to this folder) to
/// original/. Build output and dependencies are left out.
fn copyIncludes(ctx: Ctx, includes: []const []const u8, out: []const u8) !bool {
    const skip = [_][]const u8{ "zig-out", ".zig-cache", "node_modules", ".git", "zig-anything", "__pycache__" };
    for (includes) |inc| {
        if (!insideRel(inc)) {
            try ctx.err.print("error: --include {s}: give a path inside this folder\n", .{inc});
            return false;
        }
        const st = Io.Dir.cwd().statFile(ctx.io, inc, .{}) catch {
            try ctx.err.print("error: --include {s}: not found\n", .{inc});
            return false;
        };
        if (st.kind != .directory) {
            try copyFile(ctx, inc, try std.fs.path.join(ctx.arena, &.{ out, "original", inc }), false);
            continue;
        }
        var dir = try Io.Dir.cwd().openDir(ctx.io, inc, .{ .iterate = true });
        defer dir.close(ctx.io);
        var w = try dir.walk(ctx.arena);
        defer w.deinit();
        walk: while (try w.next(ctx.io)) |e| {
            if (e.kind != .file) continue;
            var parts = std.mem.tokenizeAny(u8, e.path, "/\\");
            while (parts.next()) |p| for (skip) |s| if (std.mem.eql(u8, p, s)) continue :walk;
            const from = try std.fs.path.join(ctx.arena, &.{ inc, e.path });
            try copyFile(ctx, from, try std.fs.path.join(ctx.arena, &.{ out, "original", inc, e.path }), false);
        }
    }
    return true;
}

/// `npm pack SPEC` (a registry name and range, a folder, a tarball, a git
/// URL...), unpacked into <out>/original/package. Null after an error message.
fn unpackOriginal(ctx: Ctx, spec: []const u8, dir: []const u8, out: []const u8) !?@FieldType(Original, "npm") {
    if (dry_run) |l| {
        try l.append(ctx.arena, try std.fs.path.join(ctx.arena, &.{ out, "original", "package", "..." }));
        return .{ .name = spec, .deps = null };
    }
    const cwd = Io.Dir.cwd();
    const tmp = try std.fs.path.join(ctx.arena, &.{ dir, "zig-out", "npm", "original" });
    cwd.deleteTree(ctx.io, tmp) catch {};
    try cwd.createDirPath(ctx.io, tmp);
    const tmp_abs = try cwd.realPathFileAlloc(ctx.io, tmp, ctx.arena);
    const r = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ "npm", "pack", spec, "--pack-destination", tmp_abs, "--silent" } }) catch |e| {
        try ctx.err.print("error: cannot run npm ({s}): --original needs npm\n", .{@errorName(e)});
        return null;
    };
    const tgz = std.mem.trim(u8, if (std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, r.stdout, "\n"), '\n')) |i| r.stdout[i + 1 ..] else r.stdout, " \r\n");
    if (!r.ok() or tgz.len == 0) {
        try ctx.err.print("error: npm pack {s} failed\n{s}\n", .{ spec, r.stderr });
        return null;
    }
    const dest = try std.fs.path.join(ctx.arena, &.{ out, "original" });
    cwd.deleteTree(ctx.io, dest) catch {};
    try cwd.createDirPath(ctx.io, dest);
    const x = try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ "tar", "-xzf", try std.fs.path.join(ctx.arena, &.{ tmp_abs, tgz }), "-C", dest } });
    if (!x.ok()) {
        try ctx.err.print("error: cannot unpack {s}\n{s}\n", .{ tgz, x.stderr });
        return null;
    }
    const pj_text = cwd.readFileAlloc(ctx.io, try std.fs.path.join(ctx.arena, &.{ dest, "package", "package.json" }), ctx.arena, .limited(16 << 20)) catch {
        try ctx.err.print("error: {s} has no package/package.json\n", .{tgz});
        return null;
    };
    const pj = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, pj_text, .{}) catch {
        try ctx.err.print("error: the package.json of {s} is not valid JSON\n", .{tgz});
        return null;
    };
    if (pj != .object) return null;
    const name = if (pj.object.get("name")) |n| (if (n == .string) n.string else spec) else spec;
    if (pj.object.get("bin") == null) {
        try ctx.err.print("error: the npm package {s} has no command (\"bin\" in its package.json)\n", .{name});
        return null;
    }
    const deps: ?[]const u8 = if (pj.object.get("dependencies")) |d|
        (if (d == .object and d.object.count() > 0) try std.json.Stringify.valueAlloc(ctx.arena, d, .{}) else null)
    else
        null;
    return .{ .name = name, .deps = deps };
}

fn writeJsonString(w: *Io.Writer, s: []const u8) !void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

fn configJson(arena: Allocator, bin: []const u8, plats: []const usize, original: Original) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("{\n  \"schema\": \"zig-anything/npm-front-door@1\",\n  \"bin\": ");
    try writeJsonString(w, bin);
    try w.writeAll(",\n  \"platforms\": [");
    for (plats, 0..) |p, i| {
        if (i > 0) try w.writeAll(", ");
        try writeJsonString(w, platforms[p].node);
    }
    try w.writeAll("],\n  \"original\": ");
    switch (original) {
        .none => try w.writeAll("{\"kind\": \"none\"}"),
        .npm => |n| {
            try w.writeAll("{\"kind\": \"npm\", \"dir\": \"original/package\", \"package\": ");
            try writeJsonString(w, n.name);
            try w.writeAll(", \"bin\": ");
            try writeJsonString(w, bin);
            try w.writeAll("}");
        },
        .files => |argv| {
            try w.writeAll("{\"kind\": \"files\", \"argv\": [");
            for (argv, 0..) |x, i| {
                if (i > 0) try w.writeAll(", ");
                switch (x) {
                    .literal => |s| try writeJsonString(w, s),
                    .pkg => |s| {
                        try w.writeAll("{\"pkg\": ");
                        try writeJsonString(w, s);
                        try w.writeAll("}");
                    },
                    .node => try w.writeAll("{\"node\": true}"),
                }
            }
            try w.writeAll("]}");
        },
    }
    try w.writeAll("\n}\n");
    return aw.written();
}

const shim =
    \\#!/usr/bin/env node
    \\// The command of an npm package made by `zig-anything app package`.
    \\// Generated; do not edit. Runs the Zig front door built for this platform
    \\// (native/<platform>-<arch>/), which answers the ported subcommands and runs
    \\// the original for the rest. Without a build for this platform, or with
    \\// ZIG_ANYTHING_NATIVE=0, the original runs. No install script is needed.
    \\"use strict";
    \\const { spawnSync } = require("node:child_process");
    \\const fs = require("node:fs");
    \\const path = require("node:path");
    \\const root = path.join(__dirname, "..");
    \\const cfg = JSON.parse(fs.readFileSync(path.join(root, "zig-anything.json"), "utf8"));
    \\const win = process.platform === "win32";
    \\
    \\function original() {
    \\  const o = cfg.original;
    \\  if (o.kind === "files") return o.argv.map((x) => (typeof x === "string" ? x : x.node ? process.execPath : path.join(root, x.pkg)));
    \\  if (o.kind !== "npm") return null;
    \\  // The original npm package, unpacked in this one (its own dependencies
    \\  // are this package's).
    \\  const dir = path.join(root, o.dir);
    \\  const bin = JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8")).bin;
    \\  const b = typeof bin === "string" ? bin : bin && (bin[o.bin] || Object.values(bin)[0]);
    \\  return b ? [process.execPath, path.join(dir, b)] : null;
    \\}
    \\
    \\const orig = original();
    \\const plat = process.platform + "-" + process.arch;
    \\const exe = path.join(root, "native", plat, cfg.bin + (win ? ".exe" : ""));
    \\const env = Object.assign({}, process.env, { ZIG_ANYTHING_ORIGINAL: orig ? JSON.stringify(orig) : "none" });
    \\let argv;
    \\if (process.env.ZIG_ANYTHING_NATIVE !== "0" && fs.existsSync(exe)) {
    \\  if (!win) {
    \\    try { fs.accessSync(exe, fs.constants.X_OK); } catch { try { fs.chmodSync(exe, 0o755); } catch {} }
    \\  }
    \\  argv = [exe];
    \\} else if (orig) {
    \\  argv = orig;
    \\  delete env.ZIG_ANYTHING_ORIGINAL;
    \\} else {
    \\  process.stderr.write(cfg.bin + ": this package has no build for " + plat + " and no original to run\n");
    \\  process.exit(127);
    \\}
    \\const r = spawnSync(argv[0], argv.slice(1).concat(process.argv.slice(2)), { stdio: "inherit", env, windowsHide: true });
    \\if (r.error) {
    \\  process.stderr.write(cfg.bin + ": cannot run " + argv[0] + ": " + r.error.message + "\n");
    \\  process.exit(127);
    \\}
    \\if (r.signal) process.kill(process.pid, r.signal);
    \\process.exit(r.status === null ? 1 : r.status);
    \\
;

fn validBin(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return name[0] != '.';
}

pub fn cmdAppPackage(ctx: Ctx, args: []const []const u8) !u8 {
    const a = try unitcmd.parseArgs(ctx, args, &.{ "out", "name", "version", "bin", "original", "platforms", "include" }, &.{ "lifted", "no-fallback", "force", "no-build", "dry-run" });
    if (a.positional.len != 0) return error.Usage;
    var would: std.ArrayList([]const u8) = .empty;
    dry_run = if (a.has("dry-run")) &would else null;
    defer if (dry_run != null) {
        dry_run = null;
        ctx.out.print("dry run: would write {d} file(s):\n", .{would.items.len}) catch {};
        for (would.items) |p| ctx.out.print("  {s}\n", .{p}) catch {};
    };
    const rec_dir = "zig-anything";
    const fd = try frontdoor.loadConfig(ctx, rec_dir);
    if (fd.http) {
        try ctx.err.writeAll("error: app package makes npm packages of CLI front doors; this one is an HTTP server\n");
        return 2;
    }
    const bin = a.get("bin") orelse fd.name;
    if (!validBin(bin)) {
        try ctx.err.print("error: --bin {s}: use letters, digits, '-', '_' and '.'\n", .{bin});
        return 2;
    }
    const lifted = a.has("lifted");
    if (lifted and a.get("original") != null) {
        try ctx.err.writeAll("error: --lifted packages the program without a fallback; leave out --original\n");
        return 2;
    }
    const dir = if (lifted) try std.fmt.allocPrint(ctx.arena, "{s}-lifted", .{fd.dir}) else fd.dir;
    if (lifted) {
        _ = Io.Dir.cwd().statFile(ctx.io, try std.fs.path.join(ctx.arena, &.{ dir, "src", "main.zig" }), .{}) catch {
            try ctx.err.print("error: no lifted program in {s} (run `zig-anything app lift` first)\n", .{dir});
            return 1;
        };
    } else if (dry_run == null) {
        // Older front doors: main.zig learns ZIG_ANYTHING_ORIGINAL.
        try frontdoor.writeProject(ctx, fd, fd.dir, false, null);
    }
    const plats = (try pickPlatforms(ctx, a.get("platforms") orelse "host")) orelse return 2;
    const build = !a.has("no-build") and dry_run == null;
    // The recording must still pass through the front door (lift already
    // checked the lifted program).
    if (!lifted and !a.has("force") and build) {
        if (try frontdoor.checkFrontDoor(ctx, rec_dir, fd) != 0) {
            try ctx.err.writeAll("error: the front door does not reproduce the recording; fix it, or pass --force\n");
            return 1;
        }
    }

    const pkg_name = a.get("name") orelse try std.fmt.allocPrint(ctx.arena, "{s}-zig", .{bin});
    const version = a.get("version") orelse "0.1.0";
    const out = a.get("out") orelse try std.fs.path.join(ctx.arena, &.{ "dist", pkg_name });
    const j = struct {
        fn p(x: Allocator, parts: []const []const u8) ![]const u8 {
            return std.fs.path.join(x, parts);
        }
    }.p;

    // The original, when the front door falls back or no build fits.
    const original: Original = if (lifted or a.has("no-fallback"))
        .none
    else if (a.get("original")) |spec| blk: {
        break :blk .{ .npm = (try unpackOriginal(ctx, spec, dir, out)) orelse return 1 };
    } else .{ .files = (try filesOriginal(ctx, fd, out)) orelse return 1 };
    if (original == .files and !try copyIncludes(ctx, a.all("include"), out)) return 1;

    // One build of the front door per platform, for the baseline CPU.
    for (plats) |pi| {
        const p = platforms[pi];
        const prefix = try j(ctx.arena, &.{ "zig-out", "npm", p.node });
        if (build) {
            const r = try exec.run(ctx.arena, ctx.io, ctx.env, .{
                .argv = &.{ unitcmd.zigExe(ctx.env), "build", "-Doptimize=ReleaseSafe", try std.fmt.allocPrint(ctx.arena, "-Dtarget={s}", .{p.triple}), "-Dcpu=baseline", "-Dstrip=true", "--prefix", prefix },
                .cwd = dir,
            });
            if (!r.ok()) {
                try ctx.err.print("error: zig build for {s} failed in {s}\n{s}\n", .{ p.node, dir, r.stderr });
                return 1;
            }
        }
        const built = try j(ctx.arena, &.{ dir, prefix, "bin", try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ fd.name, p.exe }) });
        try copyFile(ctx, built, try j(ctx.arena, &.{ out, "native", p.node, try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ bin, p.exe }) }), true);
    }

    try write(ctx, try j(ctx.arena, &.{ out, "bin", try std.fmt.allocPrint(ctx.arena, "{s}.js", .{bin}) }), shim, true);
    try write(ctx, try j(ctx.arena, &.{ out, "zig-anything.json" }), try configJson(ctx.arena, bin, plats, original), false);

    var pj: Io.Writer.Allocating = .init(ctx.arena);
    const w = &pj.writer;
    try w.writeAll("{\n  \"name\": ");
    try writeJsonString(w, pkg_name);
    try w.writeAll(",\n  \"version\": ");
    try writeJsonString(w, version);
    var desc: Io.Writer.Allocating = .init(ctx.arena);
    try desc.writer.print("{s}: {s} in Zig (zig-anything", .{ bin, if (lifted) "the lifted program" else "the front door" });
    if (plats.len > 0) {
        try desc.writer.writeAll("; builds for ");
        for (plats, 0..) |pi, i| try desc.writer.print("{s}{s}", .{ if (i > 0) ", " else "", platforms[pi].node });
    }
    try desc.writer.writeAll(switch (original) {
        .none => "; no fallback)",
        .npm => "; falls back to the original npm package, which it carries)",
        .files => "; falls back to the original program)",
    });
    try w.writeAll(",\n  \"description\": ");
    try writeJsonString(w, desc.written());
    try w.writeAll(",\n  \"bin\": {");
    try writeJsonString(w, bin);
    try w.print(": \"bin/{s}.js\"}},\n  \"files\": [\"bin\", \"zig-anything.json\"", .{bin});
    if (plats.len > 0) try w.writeAll(", \"native\"");
    if (original != .none) try w.writeAll(", \"original\"");
    try w.writeAll("],\n  \"engines\": {\"node\": \">=16\"}");
    if (original == .npm) if (original.npm.deps) |d| try w.print(",\n  \"dependencies\": {s}", .{d});
    try w.writeAll("\n}\n");
    try write(ctx, try j(ctx.arena, &.{ out, "package.json" }), pj.written(), false);

    if (dry_run != null) return 0;
    try ctx.out.print("npm package {s}@{s} in {s}: command {s}, {s}\n", .{ pkg_name, version, out, bin, desc.written() });
    try ctx.out.print("try it: (cd {s} && npm pack), then `npm install <tarball>`; ZIG_ANYTHING_NATIVE=0 runs the original only\n", .{out});
    return 0;
}
