//! Runs a helper process (language drivers, `zig build`) and captures its
//! output. Stdin comes from a temporary file, so large inputs cannot block.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Result = struct {
    stdout: []u8,
    stderr: []u8,
    term: std.process.Child.Term,

    pub fn ok(r: Result) bool {
        return r.term == .exited and r.term.exited == 0;
    }
};

pub const Options = struct {
    argv: []const []const u8,
    stdin: ?[]const u8 = null,
    /// Variables added to (or replacing) the parent environment.
    env: []const [2][]const u8 = &.{},
    cwd: ?[]const u8 = null,
    timeout_ms: ?u64 = null,
};

pub fn run(arena: Allocator, io: Io, parent_env: *const std.process.Environ.Map, opts: Options) !Result {
    var env: std.process.Environ.Map = .init(arena);
    for (parent_env.keys(), parent_env.values()) |k, v| try env.put(k, v);
    for (opts.env) |kv| try env.put(kv[0], kv[1]);

    const cwd_dir = Io.Dir.cwd();
    var stdin_path: ?[]const u8 = null;
    var stdin_file: ?Io.File = null;
    if (opts.stdin) |data| {
        var rnd: [8]u8 = undefined;
        io.random(&rnd);
        const base = if (parent_env.get("TMPDIR")) |t| (if (t.len > 0) t else "/tmp") else "/tmp";
        stdin_path = try std.fmt.allocPrint(arena, "{s}/za-in-{s}", .{ std.mem.trimEnd(u8, base, "/"), std.fmt.bytesToHex(rnd, .lower) });
        try cwd_dir.writeFile(io, .{ .sub_path = stdin_path.?, .data = data });
        stdin_file = try cwd_dir.openFile(io, stdin_path.?, .{});
    }
    defer if (stdin_file) |f| {
        f.close(io);
        cwd_dir.deleteFile(io, stdin_path.?) catch {};
    };

    var child = std.process.spawn(io, .{
        .argv = opts.argv,
        .cwd = if (opts.cwd) |c| .{ .path = c } else .inherit,
        .environ_map = &env,
        .stdin = if (stdin_file) |f| .{ .file = f } else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.CommandNotFound,
        else => return err,
    };
    defer child.kill(io);

    var mr_buf: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(arena, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    const timeout: Io.Timeout = if (opts.timeout_ms) |ms|
        (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(@intCast(ms)), .clock = .awake } }).toDeadline(io)
    else
        .none;
    while (mr.fill(4096, timeout)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try mr.checkAnyError();
    const term = try child.wait(io);
    return .{
        .stdout = try mr.toOwnedSlice(0),
        .stderr = try mr.toOwnedSlice(1),
        .term = term,
    };
}
