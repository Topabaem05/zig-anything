//! Runs one case of a program in a fresh sandbox folder and captures what it
//! did: stdout, stderr, exit status and the files it left in the sandbox.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const FileOut = struct {
    path: []const u8,
    content: []const u8,
};

pub const Result = struct {
    stdout: []u8,
    stderr: []u8,
    exit: ?u8 = null,
    signal: ?[]const u8 = null,
    timeout: bool = false,
    /// Files written or changed in the sandbox, sorted by path.
    files: []FileOut,
    /// Input files that are gone after the run, sorted by path.
    removed: []const []const u8 = &.{},
    /// Absolute sandbox path (for the `{{tmpdir}}` normalizer).
    sandbox: []const u8,
};

pub const Options = struct {
    command: []const []const u8,
    args: []const []const u8,
    /// `KEY=VALUE` entries; later entries win.
    env: []const []const u8,
    stdin: ?[]const u8 = null,
    files_in: []const [2][]const u8 = &.{},
    timeout_ms: u64,
    /// Parent environment (for PATH).
    parent_env: *const std.process.Environ.Map,
};

/// Folder that holds all sandboxes. `$TMPDIR` or `/tmp`.
fn tmpBase(env: *const std.process.Environ.Map) []const u8 {
    if (env.get("TMPDIR")) |t| if (t.len > 0) return std.mem.trimEnd(u8, t, "/");
    return "/tmp";
}

/// Runs the command once. All memory comes from `arena`.
pub fn run(arena: Allocator, io: Io, opts: Options) !Result {
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const tag = std.fmt.bytesToHex(rnd, .lower);
    const base = tmpBase(opts.parent_env);
    const sandbox = try std.fmt.allocPrint(arena, "{s}/za-{s}", .{ base, tag });
    const stdin_path = try std.fmt.allocPrint(arena, "{s}/za-{s}.stdin", .{ base, tag });

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, sandbox);
    defer cwd.deleteTree(io, sandbox) catch {};

    var sb_dir = try cwd.openDir(io, sandbox, .{ .iterate = true });
    defer sb_dir.close(io);

    for (opts.files_in) |f| {
        if (std.fs.path.dirname(f[0])) |d| try sb_dir.createDirPath(io, d);
        try sb_dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }

    var env_map: std.process.Environ.Map = .init(arena);
    if (opts.parent_env.get("PATH")) |p| try env_map.put("PATH", p);
    try env_map.put("HOME", sandbox);
    try env_map.put("LANG", "C.UTF-8");
    try env_map.put("LC_ALL", "C.UTF-8");
    try env_map.put("TZ", "UTC");
    try env_map.put("TERM", "dumb");
    for (opts.env) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        try env_map.put(kv[0..eq], kv[eq + 1 ..]);
    }

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, opts.command);
    try argv.appendSlice(arena, opts.args);

    var stdin_file: ?Io.File = null;
    if (opts.stdin) |data| {
        try cwd.writeFile(io, .{ .sub_path = stdin_path, .data = data });
        stdin_file = try cwd.openFile(io, stdin_path, .{});
    }
    defer if (stdin_file) |f| {
        f.close(io);
        cwd.deleteFile(io, stdin_path) catch {};
    };

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = sandbox },
        .environ_map = &env_map,
        .stdin = if (stdin_file) |f| .{ .file = f } else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var mr_buf: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(arena, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    const deadline: Io.Timeout = (Io.Timeout{ .duration = .{
        .raw = .fromMilliseconds(@intCast(opts.timeout_ms)),
        .clock = .awake,
    } }).toDeadline(io);

    var timed_out = false;
    while (mr.fill(4096, deadline)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => timed_out = true,
        else => |e| return e,
    }

    var result: Result = .{
        .stdout = try mr.toOwnedSlice(0),
        .stderr = try mr.toOwnedSlice(1),
        .files = &.{},
        .sandbox = sandbox,
    };

    if (timed_out) {
        result.timeout = true;
        // `defer child.kill` ends the process.
    } else {
        try mr.checkAnyError();
        const term = try child.wait(io);
        switch (term) {
            .exited => |code| result.exit = code,
            .signal, .stopped => |sig| result.signal = std.enums.tagName(std.posix.SIG, sig) orelse
                try std.fmt.allocPrint(arena, "{d}", .{@backingInt(sig)}),
            .unknown => |code| result.signal = try std.fmt.allocPrint(arena, "unknown:{d}", .{code}),
        }
    }

    result.files = try collectFiles(arena, io, sb_dir, opts.files_in);
    result.removed = try removedFiles(arena, io, sb_dir, opts.files_in);
    return result;
}

/// Input files that no longer exist in the sandbox.
pub fn removedFiles(arena: Allocator, io: Io, dir: Io.Dir, inputs: []const [2][]const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (inputs) |f| {
        if (dir.statFile(io, f[0], .{})) |_| {} else |_| try out.append(arena, f[0]);
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out.items;
}

/// Lists regular files in the sandbox, except input files that kept their
/// content. Sorted by path so the result is deterministic.
fn collectFiles(arena: Allocator, io: Io, dir: Io.Dir, inputs: []const [2][]const u8) ![]FileOut {
    var list: std.ArrayList(FileOut) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const content = try entry.dir.readFileAlloc(io, entry.basename, arena, .limited(64 << 20));
        const path = try arena.dupe(u8, entry.path);
        var unchanged = false;
        for (inputs) |f| {
            if (std.mem.eql(u8, f[0], path) and std.mem.eql(u8, f[1], content)) unchanged = true;
        }
        if (!unchanged) try list.append(arena, .{ .path = path, .content = content });
    }
    std.mem.sort(FileOut, list.items, {}, struct {
        fn lt(_: void, a: FileOut, b: FileOut) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lt);
    return list.toOwnedSlice(arena);
}
