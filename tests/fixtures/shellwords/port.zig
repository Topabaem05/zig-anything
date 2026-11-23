//! Zig port of Ruby's lib/shellwords.rb (unit "shellwords"):
//! shellsplit, shellescape, shelljoin.
//!
//! Ruby details kept on purpose:
//!   * `\s` is ASCII whitespace only: space, \t, \n, \v, \f, \r;
//!   * an escape outside quotes drops the backslash, except before a
//!     newline (the gsub there has no /m flag, so `.` skips "\n");
//!   * inside double quotes only \$ \` \" \\ and \<newline> lose the backslash.

const std = @import("std");
const zart = @import("zart.zig");

fn isRubySpace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', 0x0b, 0x0c, '\r' => true,
        else => false,
    };
}

fn charLen(c: u8) usize {
    return std.unicode.utf8ByteSequenceLength(c) catch 1;
}

fn unmatched(line: []const u8) error{ArgumentError} {
    zart.message("Unmatched quote: {s}", .{line});
    return error.ArgumentError;
}

pub fn shellsplit(gpa: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var field: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (true) {
        var j = i;
        while (j < line.len and isRubySpace(line[j])) j += 1;
        if (j >= line.len) break;
        var pos: usize = undefined;
        switch (line[j]) {
            '\'' => {
                const q = std.mem.indexOfScalarPos(u8, line, j + 1, '\'') orelse return unmatched(line);
                try field.appendSlice(gpa, line[j + 1 .. q]);
                pos = q + 1;
            },
            '"' => {
                var k = j + 1;
                while (true) {
                    if (k >= line.len) return unmatched(line);
                    if (line[k] == '"') break;
                    if (line[k] == '\\') {
                        if (k + 1 >= line.len) return unmatched(line);
                        k += 1 + charLen(line[k + 1]);
                    } else k += 1;
                }
                const content = line[j + 1 .. k];
                var x: usize = 0;
                while (x < content.len) {
                    if (content[x] == '\\' and x + 1 < content.len and std.mem.indexOfScalar(u8, "$`\"\\\n", content[x + 1]) != null) {
                        try field.append(gpa, content[x + 1]);
                        x += 2;
                    } else {
                        try field.append(gpa, content[x]);
                        x += 1;
                    }
                }
                pos = k + 1;
            },
            '\\' => {
                if (j + 1 < line.len) {
                    const n = charLen(line[j + 1]);
                    const end = @min(line.len, j + 1 + n);
                    if (line[j + 1] == '\n') try field.appendSlice(gpa, line[j..end]) else try field.appendSlice(gpa, line[j + 1 .. end]);
                    pos = end;
                } else {
                    try field.append(gpa, '\\');
                    pos = j + 1;
                }
            },
            else => {
                var k = j;
                while (k < line.len and !isRubySpace(line[k]) and line[k] != '\\' and line[k] != '\'' and line[k] != '"') k += 1;
                try field.appendSlice(gpa, line[j..k]);
                pos = k;
            },
        }
        // (\s|\z)?
        var sep = false;
        if (pos >= line.len) {
            sep = true;
        } else if (isRubySpace(line[pos])) {
            sep = true;
            pos += 1;
        }
        if (sep) {
            try words.append(gpa, try field.toOwnedSlice(gpa));
        }
        i = pos;
    }
    return words.items;
}

pub fn shellescape(gpa: std.mem.Allocator, str: []const u8) ![]const u8 {
    if (str.len == 0) return "''";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < str.len) {
        const c = str[i];
        const n = charLen(c);
        if (n == 1 and (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_-.,:+/@", c) != null)) {
            try out.append(gpa, c);
        } else if (c == '\n') {
            try out.appendSlice(gpa, "'\n'");
        } else {
            try out.append(gpa, '\\');
            try out.appendSlice(gpa, str[i..@min(str.len, i + n)]);
        }
        i += n;
    }
    return out.items;
}

pub fn shelljoin(gpa: std.mem.Allocator, array: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (array, 0..) |a, i| {
        if (i > 0) try out.append(gpa, ' ');
        try out.appendSlice(gpa, try shellescape(gpa, a));
    }
    return out.items;
}
