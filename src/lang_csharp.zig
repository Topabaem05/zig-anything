//! C# units: a file (or folder) of `public static` methods.
//!
//! The driver is a .NET console program compiled from the original's
//! sources, the generated wrapper and Driver.cs (`dotnet build`, rebuilt
//! only when a source changes). It analyzes the methods by reflection, and
//! records and replays calls through the zig-anything value codec. The
//! wrapper (`cs/<Unit>Zig.cs`) has one `<namespace>.Zig.<Class>` per original
//! class with the original method signatures; it calls the port through
//! `za_call_into` (NativeLibrary) and maps port errors back to .NET
//! exception types.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const exec = @import("exec.zig");
const unit_mod = @import("unit.zig");
const Unit = unit_mod.Unit;
const unitcmd = @import("unitcmd.zig");
const Ctx = unitcmd.Ctx;

const driver_cs = @embedFile("lang/csharp/Driver.cs");
const codec_cs = @embedFile("lang/csharp/Codec.cs");
const za_cs = @embedFile("lang/csharp/Za.cs");

const dotnet_env = [_][2][]const u8{
    .{ "DOTNET_CLI_TELEMETRY_OPTOUT", "1" },
    .{ "DOTNET_NOLOGO", "1" },
    .{ "DOTNET_SKIP_FIRST_TIME_EXPERIENCE", "1" },
};

/// `net<major>.0` for the installed SDK.
fn tfm(ctx: Ctx) ![]const u8 {
    const r = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ "dotnet", "--version" }, .env = &dotnet_env }) catch {
        try ctx.err.writeAll("error: cannot run dotnet (install the .NET SDK)\n");
        return error.Reported;
    };
    const v = std.mem.trim(u8, r.stdout, " \r\n");
    const dot = std.mem.indexOfScalar(u8, v, '.') orelse return error.BadDotnetVersion;
    return std.fmt.allocPrint(ctx.arena, "net{s}.0", .{v[0..dot]});
}

fn absPath(ctx: Ctx, p: []const u8) ![]const u8 {
    return Io.Dir.cwd().realPathFileAlloc(ctx.io, p, ctx.arena);
}

/// The .cs files of a unit's source: the file, or every .cs under the folder.
fn sourceFiles(ctx: Ctx, source: []const u8) ![]const []const u8 {
    const cwd = Io.Dir.cwd();
    const st = try cwd.statFile(ctx.io, source, .{});
    if (st.kind != .directory) return ctx.arena.dupe([]const u8, &.{try absPath(ctx, source)});
    var out: std.ArrayList([]const u8) = .empty;
    var dir = try cwd.openDir(ctx.io, source, .{ .iterate = true });
    defer dir.close(ctx.io);
    var w = try dir.walk(ctx.arena);
    defer w.deinit();
    while (try w.next(ctx.io)) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.basename, ".cs")) continue;
        if (std.mem.indexOf(u8, e.path, "/bin/") != null or std.mem.indexOf(u8, e.path, "/obj/") != null) continue;
        try out.append(ctx.arena, try absPath(ctx, try std.fs.path.join(ctx.arena, &.{ source, e.path })));
    }
    return out.items;
}

/// Writes the project in `dir` and builds it when its inputs changed.
/// Returns the path of the driver dll.
fn buildDriver(ctx: Ctx, dir: []const u8, sources: []const []const u8) ![]const u8 {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(ctx.io, dir);
    const t = try tfm(ctx);
    var proj: Io.Writer.Allocating = .init(ctx.arena);
    try proj.writer.print(
        \\<Project Sdk="Microsoft.NET.Sdk">
        \\  <PropertyGroup>
        \\    <OutputType>Exe</OutputType>
        \\    <TargetFramework>{s}</TargetFramework>
        \\    <AssemblyName>za_driver</AssemblyName>
        \\    <Nullable>disable</Nullable>
        \\    <ImplicitUsings>disable</ImplicitUsings>
        \\    <EnableDefaultCompileItems>false</EnableDefaultCompileItems>
        \\    <InvariantGlobalization>true</InvariantGlobalization>
        \\    <TreatWarningsAsErrors>false</TreatWarningsAsErrors>
        \\    <NoWarn>CS8632;CS0162;CS0168;CS0219</NoWarn>
        \\  </PropertyGroup>
        \\  <ItemGroup>
        \\    <Compile Include="Driver.cs" />
        \\    <Compile Include="DriverCodec.cs" />
        \\
    , .{t});
    for (sources) |s| try proj.writer.print("    <Compile Include=\"{s}\" />\n", .{s});
    try proj.writer.writeAll("  </ItemGroup>\n</Project>\n");
    const codec = try std.mem.replaceOwned(u8, ctx.arena, codec_cs, "__CODEC__", "ZaDriverCodec");

    // Rebuild only when the project or a source changed.
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(proj.written());
    h.update(driver_cs);
    h.update(codec);
    for (sources) |s| h.update(try cwd.readFileAlloc(ctx.io, s, ctx.arena, .limited(64 << 20)));
    const digest = std.fmt.bytesToHex(h.finalResult(), .lower);
    const dll = try std.fmt.allocPrint(ctx.arena, "{s}/bin/Release/{s}/za_driver.dll", .{ dir, t });
    const stamp = try std.fs.path.join(ctx.arena, &.{ dir, ".inputs.sha256" });
    if (cwd.readFileAlloc(ctx.io, stamp, ctx.arena, .limited(256))) |old| {
        if (std.mem.eql(u8, old, &digest)) if (cwd.statFile(ctx.io, dll, .{})) |_| return dll else |_| {};
    } else |_| {}

    try cwd.writeFile(ctx.io, .{ .sub_path = try std.fs.path.join(ctx.arena, &.{ dir, "za_driver.csproj" }), .data = proj.written() });
    try cwd.writeFile(ctx.io, .{ .sub_path = try std.fs.path.join(ctx.arena, &.{ dir, "Driver.cs" }), .data = driver_cs });
    try cwd.writeFile(ctx.io, .{ .sub_path = try std.fs.path.join(ctx.arena, &.{ dir, "DriverCodec.cs" }), .data = codec });
    const r = exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ "dotnet", "build", dir, "-c", "Release", "-nologo", "-v", "q", "-clp:ErrorsOnly" }, .env = &dotnet_env, .timeout_ms = 600_000 }) catch {
        try ctx.err.writeAll("error: cannot run dotnet (install the .NET SDK)\n");
        return error.Reported;
    };
    if (!r.ok()) {
        try ctx.err.print("error: dotnet build of the C# driver failed\n{s}{s}\n", .{ r.stdout, r.stderr });
        return error.Reported;
    }
    try cwd.writeFile(ctx.io, .{ .sub_path = stamp, .data = &digest });
    return dll;
}

/// analyze@1 JSON for a C# file or folder.
pub fn analyze(ctx: Ctx, source: []const u8) ![]const u8 {
    const sources = try sourceFiles(ctx, source);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (sources) |s| h.update(s);
    const tag = std.fmt.bytesToHex(h.finalResult(), .lower);
    const dir = try std.fmt.allocPrint(ctx.arena, "{s}/.drivers/csharp-analyze-{s}", .{ unit_mod.root_dir, tag[0..12] });
    const dll = try buildDriver(ctx, dir, sources);
    const r = try exec.run(ctx.arena, ctx.io, ctx.env, .{ .argv = &.{ "dotnet", dll, "analyze", sources[0] }, .env = &dotnet_env });
    if (!r.ok()) {
        try ctx.err.print("error: C# analyze failed\n{s}\n", .{r.stderr});
        return error.Reported;
    }
    // Report the path as given.
    var v = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, std.mem.trim(u8, r.stdout, " \r\n"), .{});
    try v.object.put(ctx.arena, "source", .{ .string = source });
    var aw: Io.Writer.Allocating = .init(ctx.arena);
    try std.json.Stringify.value(v, .{}, &aw.writer);
    return aw.written();
}

pub fn driverDir(arena: Allocator, u: Unit) ![]const u8 {
    return std.fs.path.join(arena, &.{ unit_mod.root_dir, "units", u.name, "csharp" });
}

/// `dotnet <driver.dll>`, after building the driver with the original and the wrapper.
pub fn driverArgv(ctx: Ctx, u: Unit) ![]const []const u8 {
    var sources: std.ArrayList([]const u8) = .empty;
    try sources.appendSlice(ctx.arena, try sourceFiles(ctx, u.source));
    try sources.append(ctx.arena, try absPath(ctx, u.wrapper));
    const dll = try buildDriver(ctx, try driverDir(ctx.arena, u), sources.items);
    return ctx.arena.dupe([]const u8, &.{ "dotnet", dll });
}

fn pascal(arena: Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var up = true;
    for (name) |c| {
        if (c == '_' or c == '-') {
            up = true;
            continue;
        }
        try out.append(arena, if (up) std.ascii.toUpper(c) else c);
        up = false;
    }
    return out.items;
}

pub fn wrapperPath(arena: Allocator, port_dir: []const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/cs/{s}Zig.cs", .{ port_dir, try pascal(arena, name) });
}

fn namesList(arena: Allocator, u: Unit) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    for (u.functions, 0..) |f, i| {
        if (i > 0) try aw.writer.writeAll(", ");
        try std.json.Stringify.encodeJsonString(f.name, .{}, &aw.writer);
    }
    return aw.written();
}

/// How a C# parameter crosses za_call_v (a Za setter), or null for JSON.
fn csTypedArg(arena: Allocator, t: []const u8, name: []const u8, i: usize) !?struct { set: []const u8, size: ?[]const u8 } {
    const base = if (std.mem.endsWith(u8, t, "?")) t[0 .. t.len - 1] else t;
    const nullable = base.len != t.len;
    const scalars = [_]struct { []const u8, []const u8 }{
        .{ "long", "I64" },   .{ "int", "I64" },   .{ "short", "I64" },  .{ "sbyte", "I64" },
        .{ "ulong", "U64" },  .{ "uint", "U64" },  .{ "ushort", "U64" }, .{ "byte", "U64" },
        .{ "double", "F64" }, .{ "float", "F64" }, .{ "bool", "Bool" },
    };
    for (scalars) |e| if (std.mem.eql(u8, base, e[0])) {
        const v = if (nullable) try std.fmt.allocPrint(arena, "@{s}.Value", .{name}) else try std.fmt.allocPrint(arena, "@{s}", .{name});
        const call = try std.fmt.allocPrint(arena, "zaZ.{s}({d}, {s})", .{ e[1], i, v });
        return .{ .set = if (nullable) try std.fmt.allocPrint(arena, "if (@{s} == null) zaZ.Nul({d}); else {s}", .{ name, i, call }) else call, .size = null };
    };
    if (nullable) return null;
    const refs = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "string", "Str", "2 * @{s}.Length + 8" }, .{ "long[]", "Longs", "8 * @{s}.Length + 8" },
        .{ "int[]", "Ints", "8 * @{s}.Length + 8" }, .{ "double[]", "Doubles", "8 * @{s}.Length + 8" },
    };
    for (refs) |e| if (std.mem.eql(u8, t, e[0])) {
        const sz = try std.mem.replaceOwned(u8, arena, e[2], "{s}", name);
        return .{ .set = try std.fmt.allocPrint(arena, "zaZ.{s}({d}, @{s})", .{ e[1], i, name }), .size = try std.fmt.allocPrint(arena, "(@{s} == null ? 0 : {s})", .{ name, sz }) };
    };
    return null;
}

/// The za_call_v part of a wrapper method (nothing when a parameter keeps
/// JSON). Code 3 falls through to the JSON call after it.
fn typedBlock(arena: Allocator, w: *Io.Writer, f: unit_mod.Function, id: usize, ret: []const u8, port: []const u8) !void {
    var sets: std.ArrayList([]const u8) = .empty;
    var sizes: std.ArrayList([]const u8) = .empty;
    for (f.params, 0..) |p, i| {
        const a = try csTypedArg(arena, p.ctype orelse "object", p.name, i) orelse return;
        try sets.append(arena, a.set);
        if (a.size) |z| try sizes.append(arena, z);
    }
    const data = if (sizes.items.len == 0) "0" else try std.mem.join(arena, " + ", sizes.items);
    try w.print("            if (global::{s}.Typed)\n            {{\n                var zaZ = global::{s}.Za.Begin({d}, {s});\n", .{ port, port, f.params.len, data });
    for (sets.items) |x| try w.print("                {s};\n", .{x});
    try w.print("                int zaRc = zaZ.Call({d});\n", .{id});
    const base = if (std.mem.endsWith(u8, ret, "?")) ret[0 .. ret.len - 1] else ret;
    const ints = [_]struct { []const u8, bool }{
        .{ "long", true },   .{ "int", true },   .{ "short", true },   .{ "sbyte", true },
        .{ "ulong", false }, .{ "uint", false }, .{ "ushort", false }, .{ "byte", false },
    };
    for (ints) |e| if (std.mem.eql(u8, base, e[0])) {
        if (e[1]) {
            try w.print("                if (zaRc == 0 && zaZ.Int({s}.MinValue, {s}.MaxValue, out var zaV)) return ({s})zaV;\n", .{ e[0], e[0], e[0] });
        } else try w.print("                if (zaRc == 0 && zaZ.UInt({s}.MaxValue, out var zaV)) return ({s})zaV;\n", .{ e[0], e[0] });
    };
    if (std.mem.eql(u8, base, "double") or std.mem.eql(u8, base, "float"))
        try w.print("                if (zaRc == 0 && zaZ.Real(out var zaV)) return ({s})zaV;\n", .{base});
    if (std.mem.eql(u8, base, "bool")) try w.writeAll("                if (zaRc == 0 && zaZ.Tag == 1) return zaZ.A != 0;\n");
    if (std.mem.eql(u8, ret, "string")) try w.writeAll("                if (zaRc == 0 && zaZ.Tag == 5) return zaZ.Text();\n");
    for ([_]struct { []const u8, []const u8 }{ .{ "long[]", "LongsOut" }, .{ "int[]", "IntsOut" }, .{ "double[]", "DoublesOut" }, .{ "string[]", "StrsOut" } }) |e| {
        if (std.mem.eql(u8, ret, e[0])) try w.print("                if (zaRc == 0 && zaZ.{s}() is {s} zaA) return zaA;\n", .{ e[1], e[0] });
        // List<T> and the interfaces Dec fills with a List<T>.
        const elem = e[0][0 .. e[0].len - 2];
        for ([_][]const u8{ "List", "IList", "IReadOnlyList", "IEnumerable" }) |g| {
            for ([_][]const u8{ "", "System.Collections.Generic.", "global::System.Collections.Generic." }) |ns| {
                if (std.mem.eql(u8, ret, try std.fmt.allocPrint(arena, "{s}{s}<{s}>", .{ ns, g, elem })))
                    try w.print("                if (zaRc == 0 && zaZ.{s}() is {s} zaA) return new System.Collections.Generic.List<{s}>(zaA);\n", .{ e[1], e[0], elem });
            }
        }
    }
    if (std.mem.eql(u8, ret, "void")) {
        try w.writeAll("                if (zaRc != 3) { zaZ.Value(typeof(void)); return; }\n            }\n");
    } else {
        try w.print("                if (zaRc != 3) return ({s})zaZ.Value(typeof({s}));\n            }}\n", .{ ret, ret });
    }
}

/// The wrapper: `<namespace>.Zig.<Class>` with the original methods, calling the port.
pub fn wrapperSource(arena: Allocator, u: Unit, lib_dir_abs: []const u8) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    const port = try std.fmt.allocPrint(arena, "ZaPort_{s}", .{u.name});
    const codec = try std.fmt.allocPrint(arena, "ZaCodec_{s}", .{u.name});
    const exc = try std.fmt.allocPrint(arena, "ZaPortException_{s}", .{u.name});
    const env_name = try std.ascii.allocUpperString(arena, u.name);
    try w.print(
        \\// Generated by zig-anything for unit "{[unit]s}". Do not edit: run
        \\// `zig-anything refresh {[unit]s}` after changing unit.json.
        \\//
        \\// Compile this file into the project and keep the port library
        \\// (lib{[lib]s}) next to the app, or set ZIG_ANYTHING_LIB_{[env]s}. Then call
        \\// the classes below in place of the originals: they have the same methods.
        \\using System;
        \\using System.Runtime.InteropServices;
        \\
        \\internal static partial class {[port]s}
        \\{{
        \\    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        \\    delegate int CallInto(byte[] name, nuint nl, byte[] args, nuint al, byte[] outBuf, nuint cap, out nuint outLen);
        \\    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        \\    delegate nuint Fetch(byte[] outBuf, nuint cap);
        \\    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        \\    internal delegate int CallV(uint id, IntPtr args, uint n, IntPtr outArg);
        \\    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        \\    delegate uint FnCount();
        \\    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        \\    delegate int FnName(uint i, byte[] outBuf, uint cap);
        \\    static CallInto callInto;
        \\    static Fetch fetch;
        \\    // za_call_v, when the library's functions are in this order and
        \\    // ZIG_ANYTHING_TYPED is not 0; else null (every call on JSON).
        \\    internal static CallV callV;
        \\    static readonly string[] names = {{ {[names]s} }};
        \\    internal static bool Typed {{ get {{ Load(); return callV != null; }} }}
        \\    static readonly object gate = new object();
        \\    [ThreadStatic] static byte[] buf;
        \\
        \\    static void Load()
        \\    {{
        \\        if (callInto != null) return;
        \\        lock (gate)
        \\        {{
        \\            if (callInto != null) return;
        \\            var path = Environment.GetEnvironmentVariable("ZIG_ANYTHING_LIB_{[env]s}");
        \\            if (string.IsNullOrEmpty(path))
        \\            {{
        \\                var file = OperatingSystem.IsMacOS() ? "lib{[lib]s}.dylib" : OperatingSystem.IsWindows() ? "{[lib]s}.dll" : "lib{[lib]s}.so";
        \\                var local = System.IO.Path.Combine(AppContext.BaseDirectory, file);
        \\                path = System.IO.File.Exists(local) ? local : System.IO.Path.Combine({[libdir]f}, file);
        \\            }}
        \\            var h = NativeLibrary.Load(path);
        \\            fetch = Marshal.GetDelegateForFunctionPointer<Fetch>(NativeLibrary.GetExport(h, "za_fetch"));
        \\            callInto = Marshal.GetDelegateForFunctionPointer<CallInto>(NativeLibrary.GetExport(h, "za_call_into"));
        \\            if (Environment.GetEnvironmentVariable("ZIG_ANYTHING_TYPED") != "0" && NativeLibrary.TryGetExport(h, "za_call_v", out var cv) && SameOrder(h))
        \\                callV = Marshal.GetDelegateForFunctionPointer<CallV>(cv);
        \\        }}
        \\    }}
        \\
        \\    static bool SameOrder(IntPtr h)
        \\    {{
        \\        if (!NativeLibrary.TryGetExport(h, "za_fn_count", out var c) || !NativeLibrary.TryGetExport(h, "za_fn_name", out var nm)) return false;
        \\        if (Marshal.GetDelegateForFunctionPointer<FnCount>(c)() != names.Length) return false;
        \\        var get = Marshal.GetDelegateForFunctionPointer<FnName>(nm);
        \\        var b = new byte[512];
        \\        for (int i = 0; i < names.Length; i++)
        \\        {{
        \\            int n = get((uint)i, b, 512);
        \\            if (n < 0 || System.Text.Encoding.UTF8.GetString(b, 0, n) != names[i]) return false;
        \\        }}
        \\        return true;
        \\    }}
        \\
        \\    public static object Call(string fn, Type ret, params object[] args)
        \\    {{
        \\        Load();
        \\        var payload = System.Text.Encoding.UTF8.GetBytes({[codec]s}.Enc(args));
        \\        var name = System.Text.Encoding.UTF8.GetBytes(fn);
        \\        buf ??= new byte[1 << 16];
        \\        int rc = callInto(name, (nuint)name.Length, payload, (nuint)payload.Length, buf, (nuint)buf.Length, out var n);
        \\        if (rc == 1)
        \\        {{
        \\            buf = new byte[(int)n];
        \\            fetch(buf, (nuint)buf.Length);
        \\        }}
        \\        else if (rc < 0) throw new OutOfMemoryException("zig-anything: the port ran out of memory");
        \\        var res = System.Text.Json.Nodes.JsonNode.Parse(System.Text.Encoding.UTF8.GetString(buf, 0, (int)n)).AsObject();
        \\        if (res.TryGetPropertyValue("ok", out var ok)) return ret == typeof(void) ? null : {[codec]s}.Dec(ok, ret);
        \\        var err = res["err"];
        \\        throw MakeException(err["type"].GetValue<string>(), err["message"]?.ToString() ?? "");
        \\    }}
        \\
        \\    static readonly System.Collections.Concurrent.ConcurrentDictionary<string, System.Reflection.ConstructorInfo> ctors = new();
        \\
        \\    // The .NET exception type with the port's error name, else {[exc]s}.
        \\    internal static Exception MakeException(string type, string message)
        \\    {{
        \\        var c = ctors.GetOrAdd(type, name =>
        \\        {{
        \\            foreach (var asm in AppDomain.CurrentDomain.GetAssemblies())
        \\                foreach (var ns in new[] {{ "System.", "System.IO.", "System.Collections.Generic.", "" }})
        \\                {{
        \\                    var t = asm.GetType(ns + name);
        \\                    if (t == null || !typeof(Exception).IsAssignableFrom(t)) continue;
        \\                    var k = t.GetConstructor(new[] {{ typeof(string) }});
        \\                    if (k != null) return k;
        \\                }}
        \\            return null;
        \\        }});
        \\        return c != null ? (Exception)c.Invoke(new object[] {{ message }}) : new {[exc]s}(type, message);
        \\    }}
        \\}}
        \\
        \\/// A port error with no .NET exception type of that name.
        \\public sealed class {[exc]s} : Exception
        \\{{
        \\    public string Type {{ get; }}
        \\    public {[exc]s}(string type, string message) : base(message) {{ Type = type; }}
        \\}}
        \\
        \\
    , .{ .unit = u.name, .lib = u.lib_base, .env = env_name, .port = port, .codec = codec, .exc = exc, .libdir = std.json.fmt(lib_dir_abs, .{}), .names = try namesList(arena, u) });
    try w.writeAll(try std.mem.replaceOwned(u8, arena, codec_cs, "__CODEC__", codec));
    var za = try std.mem.replaceOwned(u8, arena, za_cs, "__PORT__", port);
    za = try std.mem.replaceOwned(u8, arena, za, "__CODEC__", codec);
    try w.writeAll(za);

    // One static class per original class, in <namespace>.Zig.
    var owners: std.ArrayList([]const u8) = .empty;
    for (u.functions) |f| {
        const o = f.owner orelse continue;
        var seen = false;
        for (owners.items) |x| if (std.mem.eql(u8, x, o)) {
            seen = true;
        };
        if (!seen) try owners.append(arena, o);
    }
    for (owners.items) |owner| {
        const dot = std.mem.lastIndexOfScalar(u8, owner, '.');
        const ns = if (dot) |d| try std.fmt.allocPrint(arena, "{s}.Zig", .{owner[0..d]}) else "Zig";
        const cls = if (dot) |d| owner[d + 1 ..] else owner;
        try w.print("\nnamespace {s}\n{{\n    public static class {s}\n    {{\n", .{ ns, cls });
        for (u.functions, 0..) |f, fi| {
            const o = f.owner orelse continue;
            if (!std.mem.eql(u8, o, owner)) continue;
            const ret = f.creturns orelse "object";
            try w.print("        public static {s} {s}(", .{ ret, f.method orelse f.name });
            for (f.params, 0..) |p, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print("{s} @{s}", .{ p.ctype orelse "object", p.name });
            }
            const is_void = std.mem.eql(u8, ret, "void");
            try w.writeAll(")\n        {\n");
            try typedBlock(arena, w, f, fi, ret, port);
            try w.print("            {s}global::{s}.Call(\"{s}\", typeof({s})", .{ if (is_void) "" else try std.fmt.allocPrint(arena, "return ({s})", .{ret}), port, f.name, ret });
            for (f.params) |p| try w.print(", @{s}", .{p.name});
            try w.writeAll(");\n        }\n");
        }
        try w.writeAll("    }\n}\n");
    }
    return aw.written();
}
