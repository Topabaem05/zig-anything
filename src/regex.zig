//! A small backtracking regular expression engine.
//!
//! zig-anything uses it for output normalizers (`--normalize name=regex`).
//! It has no dependencies and runs on bytes. `.` consumes one whole UTF-8
//! sequence. Character classes are ASCII only.
//!
//! Supported syntax:
//!   literals, `.`, `[abc]`, `[^a-z]`, `\d \D \w \W \s \S \b`,
//!   escapes `\. \\ \t \n \r` and any escaped punctuation,
//!   `* + ? {m} {m,} {m,n}` (greedy; add `?` for lazy),
//!   groups `( )` and `(?: )` (no captures), alternation `|`, anchors `^ $`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    InvalidRegex,
    OutOfMemory,
};

const ByteSet = std.StaticBitSet(256);

const Inst = union(enum) {
    byte: u8,
    any,
    set: u32, // index into `sets`
    split: struct { x: u32, y: u32 },
    jmp: u32,
    bol,
    eol,
    word_boundary: bool, // true = \b, false = \B
    match,
};

const Node = union(enum) {
    empty,
    byte: u8,
    any,
    set: ByteSet,
    bol,
    eol,
    word_boundary: bool,
    concat: []Node,
    alt: []Node,
    repeat: struct { node: *Node, min: u32, max: ?u32, greedy: bool },
};

pub const Span = struct { start: usize, end: usize };

pub const Regex = struct {
    prog: []Inst,
    sets: []ByteSet,

    /// Upper bound of backtracking steps for one start position. A pattern
    /// that needs more steps is treated as "no match" at that position.
    pub const step_budget: usize = 200_000;

    pub fn compile(gpa: Allocator, pattern: []const u8) Error!Regex {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        var parser: Parser = .{ .src = pattern, .arena = arena_state.allocator() };
        const root = try parser.parseAlt();
        if (parser.pos != pattern.len) return error.InvalidRegex;

        var cg: Codegen = .{ .gpa = gpa };
        errdefer cg.prog.deinit(gpa);
        errdefer cg.sets.deinit(gpa);
        try cg.emitNode(root);
        _ = try cg.emit(.match);
        return .{
            .prog = try cg.prog.toOwnedSlice(gpa),
            .sets = try cg.sets.toOwnedSlice(gpa),
        };
    }

    pub fn deinit(self: *Regex, gpa: Allocator) void {
        gpa.free(self.prog);
        gpa.free(self.sets);
        self.* = undefined;
    }

    /// Returns the leftmost match at or after `from`.
    pub fn find(self: *const Regex, gpa: Allocator, input: []const u8, from: usize) Allocator.Error!?Span {
        var stack: std.ArrayList(Thread) = .empty;
        defer stack.deinit(gpa);
        var s = from;
        while (s <= input.len) : (s += 1) {
            if (try self.matchAt(gpa, &stack, input, s)) |end| return .{ .start = s, .end = end };
        }
        return null;
    }

    pub fn isMatch(self: *const Regex, gpa: Allocator, input: []const u8) Allocator.Error!bool {
        return (try self.find(gpa, input, 0)) != null;
    }

    const Thread = struct { pc: u32, sp: usize };

    fn matchAt(self: *const Regex, gpa: Allocator, stack: *std.ArrayList(Thread), input: []const u8, start: usize) Allocator.Error!?usize {
        stack.clearRetainingCapacity();
        try stack.append(gpa, .{ .pc = 0, .sp = start });
        var steps: usize = 0;
        while (stack.pop()) |t| {
            var pc = t.pc;
            var sp = t.sp;
            while (true) {
                steps += 1;
                if (steps > step_budget) return null;
                switch (self.prog[pc]) {
                    .byte => |c| {
                        if (sp < input.len and input[sp] == c) {
                            pc += 1;
                            sp += 1;
                        } else break;
                    },
                    .any => {
                        if (sp >= input.len or input[sp] == '\n') break;
                        const n = std.unicode.utf8ByteSequenceLength(input[sp]) catch 1;
                        sp = @min(input.len, sp + n);
                        pc += 1;
                    },
                    .set => |i| {
                        if (sp < input.len and self.sets[i].isSet(input[sp])) {
                            pc += 1;
                            sp += 1;
                        } else break;
                    },
                    .split => |sp2| {
                        try stack.append(gpa, .{ .pc = sp2.y, .sp = sp });
                        pc = sp2.x;
                    },
                    .jmp => |x| pc = x,
                    .bol => {
                        if (sp == 0 or input[sp - 1] == '\n') pc += 1 else break;
                    },
                    .eol => {
                        if (sp == input.len or input[sp] == '\n') pc += 1 else break;
                    },
                    .word_boundary => |want| {
                        const before = sp > 0 and isWord(input[sp - 1]);
                        const after = sp < input.len and isWord(input[sp]);
                        if ((before != after) == want) pc += 1 else break;
                    },
                    .match => return sp,
                }
            }
        }
        return null;
    }
};

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    arena: Allocator,

    fn peek(p: *Parser) ?u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else null;
    }

    fn parseAlt(p: *Parser) Error!Node {
        var branches: std.ArrayList(Node) = .empty;
        try branches.append(p.arena, try p.parseConcat());
        while (p.peek() == '|') {
            p.pos += 1;
            try branches.append(p.arena, try p.parseConcat());
        }
        if (branches.items.len == 1) return branches.items[0];
        return .{ .alt = try branches.toOwnedSlice(p.arena) };
    }

    fn parseConcat(p: *Parser) Error!Node {
        var items: std.ArrayList(Node) = .empty;
        while (p.peek()) |c| {
            if (c == '|' or c == ')') break;
            const atom = try p.parseAtom();
            try items.append(p.arena, try p.parseQuantifier(atom));
        }
        return switch (items.items.len) {
            0 => .empty,
            1 => items.items[0],
            else => .{ .concat = try items.toOwnedSlice(p.arena) },
        };
    }

    fn parseQuantifier(p: *Parser, atom: Node) Error!Node {
        var node = atom;
        while (p.peek()) |c| {
            var min: u32 = 0;
            var max: ?u32 = null;
            switch (c) {
                '*' => p.pos += 1,
                '+' => {
                    p.pos += 1;
                    min = 1;
                },
                '?' => {
                    p.pos += 1;
                    max = 1;
                },
                '{' => {
                    const save = p.pos;
                    p.pos += 1;
                    const lo = p.parseNumber() orelse {
                        // Not a quantifier: treat `{` as a literal.
                        p.pos = save;
                        return node;
                    };
                    min = lo;
                    if (p.peek() == ',') {
                        p.pos += 1;
                        max = p.parseNumber();
                    } else max = lo;
                    if (p.peek() != '}') return error.InvalidRegex;
                    p.pos += 1;
                    if (max) |m| if (m < min) return error.InvalidRegex;
                    if (min > 1000 or (max orelse 0) > 1000) return error.InvalidRegex;
                },
                else => return node,
            }
            var greedy = true;
            if (p.peek() == '?') {
                p.pos += 1;
                greedy = false;
            }
            const inner = try p.arena.create(Node);
            inner.* = node;
            node = .{ .repeat = .{ .node = inner, .min = min, .max = max, .greedy = greedy } };
        }
        return node;
    }

    fn parseNumber(p: *Parser) ?u32 {
        const start = p.pos;
        while (p.peek()) |c| {
            if (!std.ascii.isDigit(c)) break;
            p.pos += 1;
        }
        if (p.pos == start) return null;
        return std.fmt.parseInt(u32, p.src[start..p.pos], 10) catch null;
    }

    fn parseAtom(p: *Parser) Error!Node {
        const c = p.peek() orelse return error.InvalidRegex;
        p.pos += 1;
        switch (c) {
            '.' => return .any,
            '^' => return .bol,
            '$' => return .eol,
            '(' => {
                if (std.mem.startsWith(u8, p.src[p.pos..], "?:")) p.pos += 2;
                const inner = try p.parseAlt();
                if (p.peek() != ')') return error.InvalidRegex;
                p.pos += 1;
                return inner;
            },
            '[' => return .{ .set = try p.parseClass() },
            '\\' => return p.parseEscape(false),
            '*', '+', '?', ')' => return error.InvalidRegex,
            else => return .{ .byte = c },
        }
    }

    fn parseEscape(p: *Parser, in_class: bool) Error!Node {
        const c = p.peek() orelse return error.InvalidRegex;
        p.pos += 1;
        var set: ByteSet = .empty;
        switch (c) {
            'd', 'D' => {
                for ('0'..'9' + 1) |b| set.set(b);
                if (c == 'D') set.toggleAll();
                return .{ .set = set };
            },
            'w', 'W' => {
                for (0..256) |b| if (isWord(@intCast(b))) set.set(b);
                if (c == 'W') set.toggleAll();
                return .{ .set = set };
            },
            's', 'S' => {
                for (" \t\n\r\x0b\x0c") |b| set.set(b);
                if (c == 'S') set.toggleAll();
                return .{ .set = set };
            },
            'b', 'B' => {
                if (in_class) return error.InvalidRegex;
                return .{ .word_boundary = c == 'b' };
            },
            't' => return .{ .byte = '\t' },
            'n' => return .{ .byte = '\n' },
            'r' => return .{ .byte = '\r' },
            else => {
                if (std.ascii.isAlphanumeric(c)) return error.InvalidRegex;
                return .{ .byte = c };
            },
        }
    }

    fn parseClass(p: *Parser) Error!ByteSet {
        var set: ByteSet = .empty;
        var negate = false;
        if (p.peek() == '^') {
            p.pos += 1;
            negate = true;
        }
        var first = true;
        while (true) {
            const c = p.peek() orelse return error.InvalidRegex;
            if (c == ']' and !first) {
                p.pos += 1;
                break;
            }
            first = false;
            var lo: u8 = undefined;
            if (c == '\\') {
                p.pos += 1;
                switch (try p.parseEscape(true)) {
                    .byte => |b| lo = b,
                    .set => |s| {
                        set.setUnion(s);
                        continue;
                    },
                    else => return error.InvalidRegex,
                }
            } else {
                p.pos += 1;
                lo = c;
            }
            if (p.peek() == '-' and p.pos + 1 < p.src.len and p.src[p.pos + 1] != ']') {
                p.pos += 1;
                var hi = p.peek().?;
                p.pos += 1;
                if (hi == '\\') {
                    switch (try p.parseEscape(true)) {
                        .byte => |b| hi = b,
                        else => return error.InvalidRegex,
                    }
                }
                if (hi < lo) return error.InvalidRegex;
                set.setRangeValue(.{ .start = lo, .end = @as(usize, hi) + 1 }, true);
            } else {
                set.set(lo);
            }
        }
        if (negate) set.toggleAll();
        return set;
    }
};

const Codegen = struct {
    gpa: Allocator,
    prog: std.ArrayList(Inst) = .empty,
    sets: std.ArrayList(ByteSet) = .empty,

    fn emit(cg: *Codegen, inst: Inst) Error!u32 {
        if (cg.prog.items.len > 100_000) return error.InvalidRegex;
        try cg.prog.append(cg.gpa, inst);
        return @intCast(cg.prog.items.len - 1);
    }

    fn here(cg: *Codegen) u32 {
        return @intCast(cg.prog.items.len);
    }

    fn emitNode(cg: *Codegen, node: Node) Error!void {
        switch (node) {
            .empty => {},
            .byte => |b| _ = try cg.emit(.{ .byte = b }),
            .any => _ = try cg.emit(.any),
            .set => |s| {
                try cg.sets.append(cg.gpa, s);
                _ = try cg.emit(.{ .set = @intCast(cg.sets.items.len - 1) });
            },
            .bol => _ = try cg.emit(.bol),
            .eol => _ = try cg.emit(.eol),
            .word_boundary => |w| _ = try cg.emit(.{ .word_boundary = w }),
            .concat => |items| for (items) |n| try cg.emitNode(n),
            .alt => |branches| {
                // split L1, next; L1: a; jmp end; next: split L2, ... ; last branch
                var jumps: std.ArrayList(u32) = .empty;
                defer jumps.deinit(cg.gpa);
                for (branches, 0..) |b, i| {
                    if (i + 1 < branches.len) {
                        const split = try cg.emit(.{ .split = .{ .x = 0, .y = 0 } });
                        cg.prog.items[split].split.x = cg.here();
                        try cg.emitNode(b);
                        try jumps.append(cg.gpa, try cg.emit(.{ .jmp = 0 }));
                        cg.prog.items[split].split.y = cg.here();
                    } else {
                        try cg.emitNode(b);
                    }
                }
                for (jumps.items) |j| cg.prog.items[j].jmp = cg.here();
            },
            .repeat => |r| {
                var i: u32 = 0;
                while (i < r.min) : (i += 1) try cg.emitNode(r.node.*);
                if (r.max) |max| {
                    // Optional copies: (e(e(e)?)?)?
                    var splits: std.ArrayList(u32) = .empty;
                    defer splits.deinit(cg.gpa);
                    var k = r.min;
                    while (k < max) : (k += 1) {
                        const split = try cg.emit(.{ .split = .{ .x = 0, .y = 0 } });
                        try splits.append(cg.gpa, split);
                        const body = cg.here();
                        try cg.emitNode(r.node.*);
                        cg.setSplit(split, body, r.greedy);
                    }
                    const end = cg.here();
                    for (splits.items) |s| cg.patchSplitExit(s, end, r.greedy);
                } else {
                    // L1: split body, end; body: e; jmp L1; end:
                    const split = try cg.emit(.{ .split = .{ .x = 0, .y = 0 } });
                    const body = cg.here();
                    try cg.emitNode(r.node.*);
                    _ = try cg.emit(.{ .jmp = split });
                    cg.setSplit(split, body, r.greedy);
                    cg.patchSplitExit(split, cg.here(), r.greedy);
                }
            },
        }
    }

    fn setSplit(cg: *Codegen, split: u32, body: u32, greedy: bool) void {
        if (greedy) cg.prog.items[split].split.x = body else cg.prog.items[split].split.y = body;
    }

    fn patchSplitExit(cg: *Codegen, split: u32, exit: u32, greedy: bool) void {
        if (greedy) cg.prog.items[split].split.y = exit else cg.prog.items[split].split.x = exit;
    }
};

fn expectFind(pattern: []const u8, input: []const u8, expected: ?[]const u8) !void {
    const gpa = std.testing.allocator;
    var re = try Regex.compile(gpa, pattern);
    defer re.deinit(gpa);
    const span = try re.find(gpa, input, 0);
    if (expected) |e| {
        const s = span orelse return error.TestExpectedMatch;
        try std.testing.expectEqualStrings(e, input[s.start..s.end]);
    } else {
        try std.testing.expect(span == null);
    }
}

test "literals and classes" {
    try expectFind("abc", "xxabcxx", "abc");
    try expectFind("a.c", "abc", "abc");
    try expectFind("[0-9]+", "ab1234cd", "1234");
    try expectFind("[^a-z]+", "abc123def", "123");
    try expectFind("\\d{3}-\\d{4}", "call 555-1234 now", "555-1234");
    try expectFind("\\w+", "  hello_1 ", "hello_1");
    try expectFind("[a\\-z]+", "x-a-z", "-a-z");
    try expectFind("nope", "abc", null);
}

test "quantifiers and laziness" {
    try expectFind("a{2,3}", "aaaa", "aaa");
    try expectFind("a{2,}", "aaaaa", "aaaaa");
    try expectFind("a+?", "aaa", "a");
    try expectFind("<.*>", "<a><b>", "<a><b>");
    try expectFind("<.*?>", "<a><b>", "<a>");
    try expectFind("colou?r", "color", "color");
}

test "alternation, groups, anchors, boundaries" {
    try expectFind("cat|dog", "hotdog", "dog");
    try expectFind("(?:ab)+", "ababab", "ababab");
    try expectFind("^abc", "xabc", null);
    try expectFind("^abc$", "abc", "abc");
    try expectFind("\\bpid\\b", "rapid pid", "pid");
    try expectFind("(Z|[+-]\\d\\d:\\d\\d)$", "12:00+09:00", "+09:00");
}

test "dot consumes whole utf-8 sequence" {
    try expectFind("a.b", "a\xc3\x9fb", "a\xc3\x9fb");
}

test "invalid patterns" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidRegex, Regex.compile(gpa, "(abc"));
    try std.testing.expectError(error.InvalidRegex, Regex.compile(gpa, "*a"));
    try std.testing.expectError(error.InvalidRegex, Regex.compile(gpa, "[abc"));
    try std.testing.expectError(error.InvalidRegex, Regex.compile(gpa, "a{3,1}"));
    try std.testing.expectError(error.InvalidRegex, Regex.compile(gpa, "\\q"));
}

test "pathological pattern stays bounded" {
    try expectFind("(a*)*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", null);
}
