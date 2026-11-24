//! `analyze <folder>`: a port plan for a whole repository.
//!
//! Every source file of a supported language is analyzed (portable
//! functions and risks). Local imports link files: files that import each
//! other (a cycle) form one piece and move together. Pieces come in
//! dependency order, files that import nothing local first, and inside
//! one level the most portable, least risky first. `--write` saves
//! zig-anything/PLAN.md; `--json` prints the plan.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const lang_mod = @import("lang.zig");
const Lang = lang_mod.Lang;
const unit_mod = @import("unit.zig");
const unitcmd = @import("unitcmd.zig");
const libmap = @import("libmap.zig");
const Ctx = unitcmd.Ctx;

pub const FileInfo = struct {
    path: []const u8,
    lang: []const u8,
    lines: usize,
    portable: []const []const u8,
    risks: usize,
    risk_kinds: []const []const u8,
    imports: []const []const u8,
    /// Analysis failed (syntax the analyzer does not read, missing tool).
    note: ?[]const u8 = null,
};

pub const Piece = struct {
    order: usize,
    files: []const []const u8,
    depends_on: []const usize,
    portable: usize,
    risks: usize,
};

const skip_dirs = [_][]const u8{ "zig-anything", "zig", "zig-out", "node_modules", "vendor", "target", "dist", "build", "__pycache__", "venv", ".venv" };

fn isTestFile(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "test_") or std.mem.indexOf(u8, name, "_test.") != null or
        std.mem.indexOf(u8, name, ".test.") != null or std.mem.indexOf(u8, name, ".spec.") != null or
        std.mem.endsWith(u8, name, "Test.java") or std.mem.endsWith(u8, name, "Test.kt");
}

fn sourceFiles(ctx: Ctx, root: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var dir = try Io.Dir.cwd().openDir(ctx.io, root, .{ .iterate = true });
    defer dir.close(ctx.io);
    var w = try dir.walkSelectively(ctx.arena);
    defer w.deinit();
    while (try w.next(ctx.io)) |e| {
        if (e.basename.len > 0 and e.basename[0] == '.') continue;
        if (e.kind == .directory) {
            var skip = false;
            for (skip_dirs) |s| if (std.mem.eql(u8, e.basename, s)) {
                skip = true;
            };
            if (std.mem.eql(u8, e.basename, "tests") or std.mem.eql(u8, e.basename, "test") or std.mem.eql(u8, e.basename, "spec")) skip = true;
            if (!skip) try w.enter(ctx.io, e);
            continue;
        }
        if (e.kind != .file or Lang.detect(e.basename) == null or isTestFile(e.basename)) continue;
        if (std.mem.endsWith(u8, e.basename, ".h") or std.mem.endsWith(u8, e.basename, ".d.ts")) continue;
        try list.append(ctx.arena, try std.fs.path.join(ctx.arena, &.{ root, e.path }));
        if (list.items.len >= 2000) break;
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return list.items;
}

fn quoted(line: []const u8) ?[]const u8 {
    const q = std.mem.indexOfAny(u8, line, "\"'") orelse return null;
    const e = std.mem.indexOfScalarPos(u8, line, q + 1, line[q]) orelse return null;
    return line[q + 1 .. e];
}

/// Local files that `path` imports (only those in `known`).
fn localImports(ctx: Ctx, root: []const u8, path: []const u8, l: Lang, text: []const u8, known: *const std.StringHashMapUnmanaged(void)) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const dir = std.fs.path.dirname(path) orelse ".";
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        var candidates: std.ArrayList([]const u8) = .empty;
        switch (l) {
            .python => {
                // from M import a, b  |  import M, N  (M may start with dots)
                var mods: std.ArrayList([]const u8) = .empty;
                var names: std.ArrayList([]const u8) = .empty;
                if (std.mem.startsWith(u8, line, "from ")) {
                    const rest = line[5..];
                    const sp = std.mem.indexOf(u8, rest, " import ") orelse rest.len;
                    try mods.append(ctx.arena, std.mem.trim(u8, rest[0..sp], " "));
                    if (sp < rest.len) {
                        var ni = std.mem.tokenizeAny(u8, rest[sp + " import ".len ..], ", ()");
                        while (ni.next()) |n| {
                            if (std.mem.eql(u8, n, "as")) {
                                _ = ni.next();
                                continue;
                            }
                            try names.append(ctx.arena, n);
                        }
                    }
                } else if (std.mem.startsWith(u8, line, "import ")) {
                    var mi = std.mem.tokenizeAny(u8, line[7..], ", ");
                    while (mi.next()) |m| {
                        if (std.mem.eql(u8, m, "as")) {
                            _ = mi.next();
                            continue;
                        }
                        try mods.append(ctx.arena, m);
                    }
                }
                for (mods.items) |m0| {
                    const dots = m0.len - std.mem.trimStart(u8, m0, ".").len;
                    const sub = try std.mem.replaceOwned(u8, ctx.arena, std.mem.trimStart(u8, m0, "."), ".", "/");
                    // Bases: relative imports from the file's folder (one dot)
                    // or above; absolute ones from every folder up to the root.
                    var bases: std.ArrayList([]const u8) = .empty;
                    if (dots > 0) {
                        var b0: []const u8 = dir;
                        var k: usize = 1;
                        while (k < dots) : (k += 1) b0 = std.fs.path.dirname(b0) orelse b0;
                        try bases.append(ctx.arena, b0);
                    } else {
                        var b0: ?[]const u8 = dir;
                        while (b0) |bb| {
                            try bases.append(ctx.arena, bb);
                            if (std.mem.eql(u8, bb, root) or bb.len <= root.len) break;
                            b0 = std.fs.path.dirname(bb);
                        }
                        // The folder is often a package of its parent
                        // (`analyze app` with `from app.x import y`).
                        if (std.fs.path.dirname(root)) |up| try bases.append(ctx.arena, up);
                    }
                    for (bases.items) |base| {
                        const m = if (sub.len > 0) try std.fs.path.join(ctx.arena, &.{ base, sub }) else base;
                        if (sub.len > 0) {
                            try candidates.append(ctx.arena, try std.mem.concat(ctx.arena, u8, &.{ m, ".py" }));
                            try candidates.append(ctx.arena, try std.fs.path.join(ctx.arena, &.{ m, "__init__.py" }));
                        }
                        // `from pkg import module` imports a file too.
                        for (names.items) |n| try candidates.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s}/{s}.py", .{ m, n }));
                    }
                }
            },
            .js => if (std.mem.indexOf(u8, line, "from ") != null or std.mem.indexOf(u8, line, "require(") != null or std.mem.startsWith(u8, line, "import ")) {
                if (quoted(line)) |spec| if (std.mem.startsWith(u8, spec, ".")) {
                    const base = try std.fs.path.join(ctx.arena, &.{ dir, spec });
                    try candidates.append(ctx.arena, base);
                    for ([_][]const u8{ ".ts", ".js", ".mjs", ".mts", "/index.ts", "/index.js" }) |ext| try candidates.append(ctx.arena, try std.mem.concat(ctx.arena, u8, &.{ base, ext }));
                    // `./x.js` written for a `.ts` file.
                    if (std.mem.endsWith(u8, base, ".js")) try candidates.append(ctx.arena, try std.mem.concat(ctx.arena, u8, &.{ base[0 .. base.len - 3], ".ts" }));
                };
            },
            .ruby => if (std.mem.startsWith(u8, line, "require_relative")) {
                if (quoted(line)) |spec| {
                    const base = try std.fs.path.join(ctx.arena, &.{ dir, spec });
                    try candidates.append(ctx.arena, base);
                    try candidates.append(ctx.arena, try std.mem.concat(ctx.arena, u8, &.{ base, ".rb" }));
                }
            },
            .php => if (std.mem.startsWith(u8, line, "require") or std.mem.startsWith(u8, line, "include")) {
                if (quoted(line)) |spec| try candidates.append(ctx.arena, try std.fs.path.join(ctx.arena, &.{ dir, std.mem.trimStart(u8, spec, "/") }));
            },
            .c => if (std.mem.startsWith(u8, line, "#include \"")) {
                if (quoted(line)) |spec| if (std.mem.endsWith(u8, spec, ".h")) {
                    try candidates.append(ctx.arena, try std.fs.path.join(ctx.arena, &.{ dir, try std.mem.concat(ctx.arena, u8, &.{ spec[0 .. spec.len - 2], ".c" }) }));
                };
            },
            else => {},
        }
        for (candidates.items) |c0| {
            const c = try std.fs.path.resolve(ctx.arena, &.{c0});
            if (known.contains(c) and !std.mem.eql(u8, c, path)) {
                var dup = false;
                for (out.items) |x| if (std.mem.eql(u8, x, c)) {
                    dup = true;
                };
                if (!dup) try out.append(ctx.arena, c);
                // Python `from x import a, b` can name several files.
                if (l != .python) break;
            }
        }
    }
    return out.items;
}

fn analyzeFile(ctx: Ctx, root: []const u8, path: []const u8, known: *const std.StringHashMapUnmanaged(void)) !FileInfo {
    const l = Lang.detect(path).?;
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(16 << 20)) catch "";
    var info: FileInfo = .{
        .path = path,
        .lang = @tagName(l),
        .lines = std.mem.count(u8, text, "\n"),
        .portable = &.{},
        .risks = 0,
        .risk_kinds = &.{},
        .imports = try localImports(ctx, root, path, l, text, known),
    };
    var discard: Io.Writer.Discarding = .init(&.{});
    var quiet = ctx;
    quiet.err = &discard.writer;
    const res = unitcmd.analyzeSource(quiet, l, path, null) catch {
        info.note = "not analyzed (the analyzer or its language tool failed)";
        return info;
    };
    var names: std.ArrayList([]const u8) = .empty;
    for (res.analysis.functions) |f| try names.append(ctx.arena, f.name);
    info.portable = names.items;
    info.risks = res.analysis.risks.len;
    var kinds: std.ArrayList([]const u8) = .empty;
    for (res.analysis.risks) |r| {
        var dup = false;
        for (kinds.items) |k| if (std.mem.eql(u8, k, r.kind)) {
            dup = true;
        };
        if (!dup) try kinds.append(ctx.arena, r.kind);
    }
    info.risk_kinds = kinds.items;
    return info;
}

/// Tarjan's strongly connected components; returns the component of
/// every file. Components come out with dependencies first.
fn components(arena: Allocator, files: []const FileInfo, index_of: *const std.StringHashMapUnmanaged(usize)) ![]usize {
    const n = files.len;
    const comp = try arena.alloc(usize, n);
    const idx = try arena.alloc(?usize, n);
    const low = try arena.alloc(usize, n);
    const on = try arena.alloc(bool, n);
    @memset(idx, null);
    @memset(on, false);
    var stack: std.ArrayList(usize) = .empty;
    var counter: usize = 0;
    var ncomp: usize = 0;
    const S = struct {
        fn visit(a: Allocator, v: usize, fs: []const FileInfo, io: *const std.StringHashMapUnmanaged(usize), ix: []?usize, lo: []usize, onst: []bool, st: *std.ArrayList(usize), cnt: *usize, cp: []usize, nc: *usize) !void {
            ix[v] = cnt.*;
            lo[v] = cnt.*;
            cnt.* += 1;
            try st.append(a, v);
            onst[v] = true;
            for (fs[v].imports) |imp| {
                const w = io.get(imp) orelse continue;
                if (ix[w] == null) {
                    try visit(a, w, fs, io, ix, lo, onst, st, cnt, cp, nc);
                    lo[v] = @min(lo[v], lo[w]);
                } else if (onst[w]) lo[v] = @min(lo[v], ix[w].?);
            }
            if (lo[v] == ix[v].?) {
                while (true) {
                    const w = st.pop().?;
                    onst[w] = false;
                    cp[w] = nc.*;
                    if (w == v) break;
                }
                nc.* += 1;
            }
        }
    };
    for (0..n) |v| if (idx[v] == null) try S.visit(arena, v, files, index_of, idx, low, on, &stack, &counter, comp, &ncomp);
    return comp;
}

pub fn build(ctx: Ctx, root_arg: []const u8) !struct { files: []const FileInfo, pieces: []const Piece } {
    // Absolute paths: imports resolve against the folders up to the root.
    const root = try Io.Dir.cwd().realPathFileAlloc(ctx.io, root_arg, ctx.arena);
    const paths = try sourceFiles(ctx, root);
    var known: std.StringHashMapUnmanaged(void) = .empty;
    var index_of: std.StringHashMapUnmanaged(usize) = .empty;
    for (paths, 0..) |p, i| {
        const r = try std.fs.path.resolve(ctx.arena, &.{p});
        try known.put(ctx.arena, r, {});
        try index_of.put(ctx.arena, r, i);
    }
    var files: std.ArrayList(FileInfo) = .empty;
    for (paths) |p| try files.append(ctx.arena, try analyzeFile(ctx, root, try std.fs.path.resolve(ctx.arena, &.{p}), &known));
    const comp = try components(ctx.arena, files.items, &index_of);
    var ncomp: usize = 0;
    for (comp) |c| ncomp = @max(ncomp, c + 1);

    // Tarjan numbers components in reverse topological order of the
    // "imports" edges: a component gets its number after all it imports,
    // so ascending numbers put dependencies first.
    var pieces: std.ArrayList(Piece) = .empty;
    for (0..ncomp) |c| {
        var fs: std.ArrayList([]const u8) = .empty;
        var deps: std.ArrayList(usize) = .empty;
        var portable: usize = 0;
        var risks: usize = 0;
        for (files.items, comp) |f, fc| if (fc == c) {
            try fs.append(ctx.arena, f.path);
            portable += f.portable.len;
            risks += f.risks;
            for (f.imports) |imp| {
                const d = comp[index_of.get(imp).?];
                if (d == c) continue;
                var dup = false;
                for (deps.items) |x| if (x == d) {
                    dup = true;
                };
                if (!dup) try deps.append(ctx.arena, d);
            }
        };
        try pieces.append(ctx.arena, .{ .order = c, .files = fs.items, .depends_on = deps.items, .portable = portable, .risks = risks });
    }
    // Levels: a piece's level is one more than its deepest dependency.
    const level = try ctx.arena.alloc(usize, pieces.items.len);
    for (pieces.items, 0..) |p, i| {
        var lv: usize = 0;
        for (p.depends_on) |d| lv = @max(lv, level[d] + 1);
        level[i] = lv;
    }
    const Ranked = struct { level: usize, piece: Piece };
    var ranked = try ctx.arena.alloc(Ranked, pieces.items.len);
    for (pieces.items, 0..) |p, i| ranked[i] = .{ .level = level[i], .piece = p };
    std.mem.sort(Ranked, ranked, {}, struct {
        fn lt(_: void, a: Ranked, b: Ranked) bool {
            if (a.level != b.level) return a.level < b.level;
            if (a.piece.portable != b.piece.portable) return a.piece.portable > b.piece.portable;
            if (a.piece.risks != b.piece.risks) return a.piece.risks < b.piece.risks;
            return std.mem.lessThan(u8, a.piece.files[0], b.piece.files[0]);
        }
    }.lt);
    // Renumber: step numbers in plan order, dependencies as step numbers.
    const step_of = try ctx.arena.alloc(usize, pieces.items.len);
    for (ranked, 0..) |r, i| step_of[r.piece.order] = i + 1;
    var out: std.ArrayList(Piece) = .empty;
    for (ranked) |r| {
        var p = r.piece;
        const deps = try ctx.arena.alloc(usize, p.depends_on.len);
        for (p.depends_on, deps) |d, *o| o.* = step_of[d];
        std.mem.sort(usize, deps, {}, std.sort.asc(usize));
        p.depends_on = deps;
        p.order = step_of[r.piece.order];
        try out.append(ctx.arena, p);
    }
    return .{ .files = files.items, .pieces = out.items };
}

fn rel(cwd_abs: []const u8, p: []const u8) []const u8 {
    if (std.mem.startsWith(u8, p, cwd_abs) and p.len > cwd_abs.len and p[cwd_abs.len] == '/') return p[cwd_abs.len + 1 ..];
    return p;
}

pub fn cmdPlan(ctx: Ctx, root: []const u8, json: bool, write: bool) !u8 {
    const plan = try build(ctx, root);
    const manifest_deps = try libmap.dependencies(ctx.arena, ctx.io, root);
    const cwd_abs = try Io.Dir.cwd().realPathFileAlloc(ctx.io, ".", ctx.arena);
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    if (json) {
        try std.json.Stringify.value(.{ .schema = "zig-anything/plan@1", .root = root, .files = plan.files, .pieces = plan.pieces, .dependencies = manifest_deps }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &aw.writer);
        try aw.writer.writeByte('\n');
        try ctx.out.writeAll(aw.written());
        return 0;
    }
    const w = &aw.writer;
    var total_portable: usize = 0;
    var langs: std.ArrayList([]const u8) = .empty;
    for (plan.files) |f| {
        total_portable += f.portable.len;
        var dup = false;
        for (langs.items) |x| if (std.mem.eql(u8, x, f.lang)) {
            dup = true;
        };
        if (!dup) try langs.append(ctx.arena, f.lang);
    }
    try w.print("# Port plan for {s}\n\n{d} source file(s) ({s}), {d} portable function(s), {d} piece(s).\n", .{ root, plan.files.len, try std.mem.join(ctx.arena, ", ", langs.items), total_portable, plan.pieces.len });
    try w.writeAll("Files that import each other form one piece and move together. Steps come in dependency order: a step only depends on earlier steps.\n\n");
    try w.writeAll("| Step | Files | Portable | Risks | After step |\n|---:|---|---:|---:|---|\n");
    for (plan.pieces) |p| {
        var files: std.ArrayList(u8) = .empty;
        for (p.files, 0..) |f, i| {
            if (i > 0) try files.appendSlice(ctx.arena, ", ");
            try files.print(ctx.arena, "`{s}`", .{rel(cwd_abs, f)});
        }
        var deps: std.ArrayList(u8) = .empty;
        for (p.depends_on, 0..) |d, i| {
            if (i > 0) try deps.appendSlice(ctx.arena, ", ");
            try deps.print(ctx.arena, "{d}", .{d});
        }
        try w.print("| {d} | {s} | {d} | {d} | {s} |\n", .{ p.order, files.items, p.portable, p.risks, if (deps.items.len == 0) "-" else deps.items });
    }
    try w.writeAll("\n## Files\n\n| File | Lang | Lines | Portable functions | Risks |\n|---|---|---:|---|---|\n");
    for (plan.files) |f| {
        const names = if (f.portable.len == 0) (f.note orelse "none") else try std.mem.join(ctx.arena, ", ", f.portable);
        try w.print("| `{s}` | {s} | {d} | {s} | {d}{s}{s}{s} |\n", .{ rel(cwd_abs, f.path), f.lang, f.lines, names, f.risks, if (f.risk_kinds.len > 0) " (" else "", try std.mem.join(ctx.arena, ", ", f.risk_kinds), if (f.risk_kinds.len > 0) ")" else "" });
    }
    if (manifest_deps.len > 0) {
        try w.writeAll("\n## Dependencies\n\nWhat the code imports from its manifests, and what replaces it in Zig. `unknown` means the table has no entry: check by hand (see src/libmap.zig).\n\n| Dependency | Lang | Declared in | In Zig | Fit | Note |\n|---|---|---|---|---|---|\n");
        for (manifest_deps) |d| try w.print("| `{s}` | {s} | {s} | {s} | {s} | {s} |\n", .{ d.name, d.lang, d.from, d.zig, @tagName(d.fit), d.note });
    }
    var any_pitfall = false;
    for (langs.items) |l| {
        const ps = libmap.pitfalls(l);
        if (ps.len == 0) continue;
        if (!any_pitfall) try w.writeAll("\n## Watch for\n\nWhat the source language does that a Zig port must reproduce on purpose.\n");
        any_pitfall = true;
        try w.print("\n{s}:\n\n", .{l});
        for (ps) |p| try w.print("- {s}\n", .{p});
    }
    // First command to run.
    for (plan.pieces) |p| if (p.portable > 0) {
        try w.print("\nStart with step {d}: `zig-anything bridge {s}`, then `record`, port, `diff` and `gate`.\n", .{ p.order, rel(cwd_abs, p.files[0]) });
        break;
    };
    try ctx.out.writeAll(aw.written());
    if (write) {
        const path = try std.fs.path.join(ctx.arena, &.{ unit_mod.root_dir, "PLAN.md" });
        try Io.Dir.cwd().createDirPath(ctx.io, unit_mod.root_dir);
        try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = aw.written() });
        try ctx.err.print("wrote {s}\n", .{path});
    }
    return 0;
}
