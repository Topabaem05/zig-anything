//! Dependencies of a repository and what replaces them in Zig, for
//! `analyze <folder>`. Dependencies come from the manifests (requirements.txt,
//! pyproject.toml, package.json, go.mod, Gemfile, composer.json, pom.xml,
//! build.gradle[.kts]). The table names only what the Zig standard library
//! has; a dependency that is not in it is reported as unknown, never guessed.
//! Adding a mapping is one entry in `table`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Fit = enum {
    /// The standard library does the same job.
    good,
    /// The common case is covered; check the rest.
    partial,
    /// Nothing in Zig's standard library: keep the code that uses it in the
    /// original language, or write the part you need.
    none,
    unknown,
};

pub const Entry = struct {
    lang: []const u8,
    names: []const []const u8,
    zig: []const u8,
    fit: Fit,
    note: []const u8 = "",
};

pub const table = [_]Entry{
    // Python
    .{ .lang = "python", .names = &.{ "json", "orjson", "ujson", "simplejson" }, .zig = "std.json", .fit = .good },
    .{ .lang = "python", .names = &.{"base64"}, .zig = "std.base64", .fit = .good },
    .{ .lang = "python", .names = &.{ "hashlib", "hmac" }, .zig = "std.crypto (hash, auth)", .fit = .good },
    .{ .lang = "python", .names = &.{ "zlib", "gzip" }, .zig = "std.compress.flate", .fit = .partial, .note = "check that the compression level and the output bytes match where they are compared" },
    .{ .lang = "python", .names = &.{ "zstandard", "zstd" }, .zig = "std.compress.zstd", .fit = .partial, .note = "decompression" },
    .{ .lang = "python", .names = &.{ "urllib", "requests", "httpx", "urllib3" }, .zig = "std.http.Client", .fit = .partial, .note = "HTTP/1.1 client; sessions, retries and cookies are yours" },
    .{ .lang = "python", .names = &.{ "re", "regex" }, .zig = "none in std", .fit = .none, .note = "write the matcher by hand for fixed patterns, or keep the function in Python" },
    .{ .lang = "python", .names = &.{ "numpy", "pandas", "scipy" }, .zig = "none in std", .fit = .none, .note = "keep array code in Python; port the scalar loops around it" },
    .{ .lang = "python", .names = &.{ "pyyaml", "yaml", "ruamel.yaml" }, .zig = "none in std", .fit = .none },
    .{ .lang = "python", .names = &.{ "datetime", "time" }, .zig = "std.time, zart.time()", .fit = .partial, .note = "calendar math and time zones are yours; record with --pin-clock" },
    .{ .lang = "python", .names = &.{"random"}, .zig = "zart.random(), zart.randint()", .fit = .partial, .note = "zart repeats CPython's MT19937 after seed(0) under --pin-clock" },
    .{ .lang = "python", .names = &.{"unicodedata"}, .zig = "none in std", .fit = .none, .note = "std.unicode covers UTF-8 only: no normalization or categories" },
    .{ .lang = "python", .names = &.{"struct"}, .zig = "std.mem.readInt / writeInt", .fit = .good },
    .{ .lang = "python", .names = &.{ "sqlite3", "psycopg", "psycopg2", "sqlalchemy" }, .zig = "none in std", .fit = .none, .note = "database access stays in Python; record the app with --db-dump" },
    // JavaScript / TypeScript
    .{ .lang = "js", .names = &.{ "crypto-js", "js-sha256", "md5", "sha1" }, .zig = "std.crypto", .fit = .good },
    .{ .lang = "js", .names = &.{ "pako", "fflate", "zlib" }, .zig = "std.compress.flate", .fit = .partial },
    .{ .lang = "js", .names = &.{ "axios", "node-fetch", "got", "undici" }, .zig = "std.http.Client", .fit = .partial, .note = "the wasm build has no sockets: keep network calls in JS" },
    .{ .lang = "js", .names = &.{ "lodash", "underscore", "ramda" }, .zig = "std (mem, sort, hash_map)", .fit = .partial, .note = "port only the helpers the unit calls" },
    .{ .lang = "js", .names = &.{ "yaml", "js-yaml" }, .zig = "none in std", .fit = .none },
    .{ .lang = "js", .names = &.{ "react", "react-dom", "vue", "svelte", "express", "fastify", "koa" }, .zig = "none", .fit = .none, .note = "framework code stays in JS; port the pure functions it calls" },
    .{ .lang = "js", .names = &.{ "uuid", "nanoid" }, .zig = "std.crypto.random", .fit = .partial, .note = "format the bytes as the library does" },
    // Go
    .{ .lang = "go", .names = &.{"github.com/google/uuid"}, .zig = "std.crypto.random", .fit = .partial },
    .{ .lang = "go", .names = &.{"golang.org/x/crypto"}, .zig = "std.crypto", .fit = .partial, .note = "check each algorithm (bcrypt, argon2, chacha20poly1305 are in std.crypto)" },
    .{ .lang = "go", .names = &.{ "gopkg.in/yaml.v3", "gopkg.in/yaml.v2", "github.com/goccy/go-yaml" }, .zig = "none in std", .fit = .none },
    .{ .lang = "go", .names = &.{ "github.com/gin-gonic/gin", "github.com/labstack/echo/v4", "github.com/gofiber/fiber/v2" }, .zig = "std.http.Server", .fit = .partial, .note = "routing and middleware are yours; or keep the server in Go and port its handlers' logic" },
    // Ruby
    .{ .lang = "ruby", .names = &.{ "json", "oj" }, .zig = "std.json", .fit = .good },
    .{ .lang = "ruby", .names = &.{ "rails", "sinatra", "rack" }, .zig = "none", .fit = .none, .note = "framework code stays in Ruby" },
    .{ .lang = "ruby", .names = &.{"nokogiri"}, .zig = "none in std", .fit = .none },
    // Java / Kotlin
    .{ .lang = "java", .names = &.{ "jackson-databind", "gson", "moshi" }, .zig = "std.json", .fit = .good },
    .{ .lang = "java", .names = &.{ "guava", "commons-lang3", "commons-collections4" }, .zig = "std (mem, sort, hash_map)", .fit = .partial, .note = "port only the helpers the unit calls" },
    .{ .lang = "java", .names = &.{ "spring-boot-starter-web", "spring-web", "spring-boot-starter" }, .zig = "none", .fit = .none, .note = "framework code stays in Java" },
    .{ .lang = "kotlin", .names = &.{ "kotlinx-serialization-json", "kotlinx-serialization-core" }, .zig = "std.json", .fit = .good },
    .{ .lang = "kotlin", .names = &.{"kotlinx-coroutines-core"}, .zig = "std.Thread", .fit = .partial, .note = "ports are synchronous: keep suspend functions in Kotlin" },
    // PHP
    .{ .lang = "php", .names = &.{"symfony/yaml"}, .zig = "none in std", .fit = .none },
    .{ .lang = "php", .names = &.{"guzzlehttp/guzzle"}, .zig = "std.http.Client", .fit = .partial },
    .{ .lang = "php", .names = &.{ "laravel/framework", "symfony/http-kernel", "slim/slim" }, .zig = "none", .fit = .none, .note = "framework code stays in PHP" },
};

/// What a language does that a Zig port must reproduce on purpose.
pub fn pitfalls(lang: []const u8) []const []const u8 {
    const P = []const []const u8;
    const map = .{
        .{ "python", @as(P, &.{
            "int has no size limit: an i64 port fails on bigger values (diff shows them)",
            "`//` and `%` floor toward minus infinity (@divFloor, @mod)",
            "sum() of floats is compensated (Neumaier) since 3.12",
            "str indexes and len() count code points, not bytes",
            "dicts keep insertion order",
        }) },
        .{ "js", @as(P, &.{
            "every number is an f64; integers are exact only up to 2^53",
            "strings are UTF-16: length and indexes count code units",
            "Array.prototype.sort without a comparator sorts as strings",
            "`%` keeps the sign of the dividend (@rem)",
        }) },
        .{ "go", @as(P, &.{
            "on arm64 (also ppc64, riscv64, s390x) the compiler fuses x*y+z into one FMA: use @mulAdd there",
            "int and uint are 64-bit on 64-bit targets; integer overflow wraps",
            "map iteration order is random: sort keys before output",
        }) },
        .{ "ruby", @as(P, &.{
            "Integer has no size limit",
            "`/` on integers floors toward minus infinity; `%` follows the divisor's sign",
            "strings carry an encoding; methods may raise on invalid bytes",
        }) },
        .{ "java", @as(P, &.{
            "int and long overflow wraps (+%, -%, *%)",
            "String is UTF-16; length() counts code units",
            "`/` and `%` truncate toward zero (@divTrunc, @rem)",
        }) },
        .{ "kotlin", @as(P, &.{
            "Int and Long overflow wraps (+%, -%, *%)",
            "String is UTF-16; length counts code units",
            "nullable types: a null argument must stay a null, not a default",
        }) },
        .{ "php", @as(P, &.{
            "loose comparison (==) converts types; port the exact rules or use ===",
            "integer overflow becomes a float",
            "arrays are ordered maps: list and map in one type",
        }) },
        .{ "c", @as(P, &.{
            "undefined behavior in the original (overflow, aliasing) may differ from Zig's checks: the recording shows what it did",
            "int and long sizes depend on the target",
        }) },
    };
    inline for (map) |m| if (std.mem.eql(u8, m[0], lang)) return m[1];
    return &.{};
}

pub const Dep = struct {
    lang: []const u8,
    name: []const u8,
    /// Manifest it was declared in.
    from: []const u8,
    zig: []const u8,
    fit: Fit,
    note: []const u8 = "",
};

pub fn lookup(lang: []const u8, name: []const u8) ?Entry {
    const lname = if (std.mem.eql(u8, lang, "ts")) "js" else lang;
    for (table) |e| {
        if (!std.mem.eql(u8, e.lang, lname)) continue;
        for (e.names) |n| if (std.ascii.eqlIgnoreCase(n, name)) return e;
    }
    return null;
}

fn add(arena: Allocator, out: *std.ArrayList(Dep), lang: []const u8, name0: []const u8, from: []const u8) !void {
    const name = std.mem.trim(u8, name0, " \t\r\"'");
    if (name.len == 0) return;
    for (out.items) |d| if (std.mem.eql(u8, d.lang, lang) and std.mem.eql(u8, d.name, name)) return;
    const e = lookup(lang, name);
    try out.append(arena, .{
        .lang = lang,
        .name = try arena.dupe(u8, name),
        .from = from,
        .zig = if (e) |x| x.zig else "unknown",
        .fit = if (e) |x| x.fit else .unknown,
        .note = if (e) |x| x.note else "",
    });
}

/// The name in a requirement line: up to the first version or marker character.
fn reqName(line: []const u8) []const u8 {
    var end: usize = 0;
    while (end < line.len) : (end += 1) {
        const c = line[end];
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) break;
    }
    return line[0..end];
}

fn readOpt(arena: Allocator, io: Io, dir: Io.Dir, name: []const u8) ?[]const u8 {
    return dir.readFileAlloc(io, name, arena, .limited(4 << 20)) catch null;
}

/// Dependencies declared by the manifests in `root`.
pub fn dependencies(arena: Allocator, io: Io, root: []const u8) ![]const Dep {
    var dir = Io.Dir.cwd().openDir(io, root, .{}) catch return &.{};
    defer dir.close(io);
    var out: std.ArrayList(Dep) = .empty;
    if (readOpt(arena, io, dir, "requirements.txt")) |t| {
        var it = std.mem.splitScalar(u8, t, '\n');
        while (it.next()) |l0| {
            const l = std.mem.trim(u8, l0, " \t\r");
            if (l.len == 0 or l[0] == '#' or l[0] == '-') continue;
            try add(arena, &out, "python", reqName(l), "requirements.txt");
        }
    }
    if (readOpt(arena, io, dir, "pyproject.toml")) |t| {
        // dependencies = ["a>=1", "b"] in [project].
        if (std.mem.indexOf(u8, t, "dependencies")) |i| if (std.mem.indexOfScalarPos(u8, t, i, '[')) |s| if (std.mem.indexOfScalarPos(u8, t, s, ']')) |e| {
            var it = std.mem.splitScalar(u8, t[s + 1 .. e], ',');
            while (it.next()) |raw| try add(arena, &out, "python", reqName(std.mem.trim(u8, raw, " \t\r\n\"'")), "pyproject.toml");
        };
    }
    if (readOpt(arena, io, dir, "package.json")) |t| {
        if (std.json.parseFromSliceLeaky(std.json.Value, arena, t, .{})) |v| {
            if (v == .object) if (v.object.get("dependencies")) |d| if (d == .object) {
                for (d.object.keys()) |k| try add(arena, &out, "js", k, "package.json");
            };
        } else |_| {}
    }
    if (readOpt(arena, io, dir, "go.mod")) |t| {
        var it = std.mem.splitScalar(u8, t, '\n');
        var in_block = false;
        while (it.next()) |l0| {
            const l = std.mem.trim(u8, l0, " \t\r");
            if (std.mem.startsWith(u8, l, "require (")) {
                in_block = true;
                continue;
            }
            if (in_block and std.mem.eql(u8, l, ")")) {
                in_block = false;
                continue;
            }
            const spec = if (in_block) l else if (std.mem.startsWith(u8, l, "require ")) l["require ".len..] else continue;
            if (spec.len == 0 or std.mem.startsWith(u8, spec, "//")) continue;
            const sp = std.mem.indexOfScalar(u8, spec, ' ') orelse spec.len;
            if (std.mem.indexOf(u8, spec, "// indirect") != null) continue;
            try add(arena, &out, "go", spec[0..sp], "go.mod");
        }
    }
    if (readOpt(arena, io, dir, "Gemfile")) |t| {
        var it = std.mem.splitScalar(u8, t, '\n');
        while (it.next()) |l0| {
            const l = std.mem.trim(u8, l0, " \t\r");
            if (!std.mem.startsWith(u8, l, "gem ")) continue;
            const rest = std.mem.trim(u8, l[4..], " ");
            const end = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
            try add(arena, &out, "ruby", rest[0..end], "Gemfile");
        }
    }
    if (readOpt(arena, io, dir, "composer.json")) |t| {
        if (std.json.parseFromSliceLeaky(std.json.Value, arena, t, .{})) |v| {
            if (v == .object) if (v.object.get("require")) |d| if (d == .object) {
                for (d.object.keys()) |k| {
                    if (std.mem.eql(u8, k, "php") or std.mem.startsWith(u8, k, "ext-")) continue;
                    try add(arena, &out, "php", k, "composer.json");
                }
            };
        } else |_| {}
    }
    if (readOpt(arena, io, dir, "pom.xml")) |t| {
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, t, pos, "<dependency>")) |d| {
            const end = std.mem.indexOfPos(u8, t, d, "</dependency>") orelse break;
            if (std.mem.indexOfPos(u8, t[0..end], d, "<artifactId>")) |a| {
                const s = a + "<artifactId>".len;
                if (std.mem.indexOfPos(u8, t, s, "</artifactId>")) |e| try add(arena, &out, "java", t[s..e], "pom.xml");
            }
            pos = end;
        }
    }
    for ([_][]const u8{ "build.gradle", "build.gradle.kts" }) |g| if (readOpt(arena, io, dir, g)) |t| {
        const lang = if (std.mem.endsWith(u8, g, ".kts")) "kotlin" else "java";
        var it = std.mem.splitScalar(u8, t, '\n');
        while (it.next()) |l0| {
            const l = std.mem.trim(u8, l0, " \t\r");
            if (!(std.mem.startsWith(u8, l, "implementation") or std.mem.startsWith(u8, l, "api"))) continue;
            const q = std.mem.indexOfAny(u8, l, "\"'") orelse continue;
            const q2 = std.mem.indexOfAnyPos(u8, l, q + 1, "\"'") orelse continue;
            var parts = std.mem.splitScalar(u8, l[q + 1 .. q2], ':');
            _ = parts.next();
            if (parts.next()) |artifact| try add(arena, &out, lang, artifact, g);
        }
    };
    return out.items;
}

test "dependency table lookups" {
    try std.testing.expectEqual(Fit.good, lookup("python", "json").?.fit);
    try std.testing.expectEqual(Fit.none, lookup("js", "react").?.fit);
    try std.testing.expect(lookup("python", "not-a-package") == null);
    try std.testing.expectEqualStrings("requests", reqName("requests>=2.0 ; python_version > '3'"));
    try std.testing.expect(pitfalls("go").len > 0);
}
