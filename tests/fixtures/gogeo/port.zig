//! Zig port of tests/fixtures/gogeo/geo.go. Go structs arrive as Zig
//! structs with the same field names.
const std = @import("std");
const zart = @import("zart.zig");

pub const Point = struct { X: f64, Y: f64 };
pub const Box = struct { Name: []const u8, Min: Point, Max: Point };

/// Go's math.Hypot: inf wins over NaN, then scaled sqrt.
fn hypot(p: f64, q: f64) f64 {
    if (std.math.isInf(p) or std.math.isInf(q)) return std.math.inf(f64);
    if (std.math.isNan(p) or std.math.isNan(q)) return std.math.nan(f64);
    var a = @abs(p);
    var b = @abs(q);
    if (a < b) std.mem.swap(f64, &a, &b);
    if (a == 0) return 0;
    const r = b / a;
    // Go fuses 1+r*r into one FMA where math.Hypot is plain Go (arm64,
    // ppc64, riscv64, s390x); amd64 and 386 use assembly without FMA.
    const s = switch (@import("builtin").cpu.arch) {
        .aarch64, .aarch64_be, .powerpc64, .powerpc64le, .riscv64, .s390x => @mulAdd(f64, r, r, 1),
        else => 1 + r * r,
    };
    return a * @sqrt(s);
}

pub fn Dist(a: Point, b: Point) f64 {
    return hypot(b.X - a.X, b.Y - a.Y);
}

pub fn Mid(a: Point, b: Point) Point {
    return .{ .X = (a.X + b.X) / 2, .Y = (a.Y + b.Y) / 2 };
}

pub fn Area(b: Box) !f64 {
    const w = b.Max.X - b.Min.X;
    const h = b.Max.Y - b.Min.Y;
    if (w < 0 or h < 0) {
        zart.message("inverted box {s}", .{b.Name});
        return error.GoError;
    }
    return w * h;
}
