//! Zig port of tests/fixtures/mathx/mathx.c (unit "mathx"): same symbols,
//! same C signatures, same results, same crashes.

const std = @import("std");

pub export fn floor_div(a: c_int, b: c_int) callconv(.c) c_int {
    if (b == 0) return 0;
    if (a == std.math.minInt(c_int) and b == -1) return a;
    return @divFloor(a, b);
}

pub export fn fnv1a(s: [*:0]const u8) callconv(.c) u32 {
    var h: u32 = 2166136261;
    for (std.mem.span(s)) |c| {
        h ^= c;
        h *%= 16777619;
    }
    return h;
}

pub export fn count_vowels(s: [*:0]const u8) callconv(.c) usize {
    var n: usize = 0;
    for (std.mem.span(s)) |c| {
        if (std.mem.indexOfScalar(u8, "aeiouAEIOU", c) != null) n += 1;
    }
    return n;
}

pub export fn lerp(a: f64, b: f64, t: f64) callconv(.c) f64 {
    return a + (b - a) * t;
}

pub export fn halve(x: f32) callconv(.c) f32 {
    return x / 2.0;
}

pub export fn is_pow2(x: u64) callconv(.c) bool {
    return x != 0 and (x & (x - 1)) == 0;
}

/// The original dereferences NULL for negative input; do the same signal.
pub export fn checked_half(x: c_int) callconv(.c) c_int {
    if (x < 0) std.posix.raise(.SEGV) catch {};
    return @divTrunc(x, 2);
}

pub export fn uses_helper(x: c_int) callconv(.c) c_int {
    return (x +% 1) -% 1;
}
