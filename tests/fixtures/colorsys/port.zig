//! Zig port of CPython's Lib/colorsys.py (unit "colorsys").
//!
//! It keeps Python's number rules, because the recording checks them:
//!   * a number argument stays an int or a float; `max()` returns the
//!     original object, so int inputs can give int outputs;
//!   * `x / y` and `x % y` raise ZeroDivisionError when y == 0;
//!   * float `%` takes the sign of the divisor;
//!   * `int(nan)` raises ValueError, `int(inf)` raises OverflowError;
//!   * operations run in the same order as in Python (no reassociation).

const std = @import("std");
const zart = @import("zart.zig");

/// A Python number: int or float.
pub const Num = union(enum) {
    int: i64,
    float: f64,

    pub fn zartDecode(arena: std.mem.Allocator, v: zart.Value) zart.DecodeError!Num {
        _ = arena;
        return switch (v) {
            .integer => |i| .{ .int = i },
            .float => |f| .{ .float = f },
            .object => .{ .float = try zart.decode(f64, undefined, v) },
            else => error.TypeError,
        };
    }

    pub fn zartEncode(self: Num, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .int => |i| try zart.writeInt(w, i),
            .float => |f| try zart.writeFloat(w, f),
        }
    }

    fn fv(self: Num) f64 {
        return switch (self) {
            .int => |i| @floatFromInt(i),
            .float => |x| x,
        };
    }

    fn of(x: f64) Num {
        return .{ .float = x };
    }

    fn add(a: Num, b: Num) Num {
        if (a == .int and b == .int) return .{ .int = a.int + b.int };
        return of(a.fv() + b.fv());
    }

    fn sub(a: Num, b: Num) Num {
        if (a == .int and b == .int) return .{ .int = a.int - b.int };
        return of(a.fv() - b.fv());
    }

    fn mul(a: Num, b: Num) Num {
        if (a == .int and b == .int) return .{ .int = a.int * b.int };
        return of(a.fv() * b.fv());
    }

    fn eq(a: Num, b: Num) bool {
        return a.fv() == b.fv();
    }

    fn lt(a: Num, b: Num) bool {
        return a.fv() < b.fv();
    }
};

const Triple = struct { Num, Num, Num };

fn div(a: Num, b: Num) !f64 {
    if (b.fv() == 0) {
        zart.message("{s}", .{if (a == .int and b == .int) "division by zero" else "float division by zero"});
        return error.ZeroDivisionError;
    }
    return a.fv() / b.fv();
}

/// Python float `%` (Objects/floatobject.c float_rem).
fn pymod(x: f64, y: f64) f64 {
    var m = @rem(x, y);
    if (m != 0) {
        if ((y < 0) != (m < 0)) m += y;
    } else {
        m = std.math.copysign(@as(f64, 0.0), y);
    }
    return m;
}

/// Python `max(a, b, c)`: the first item that no later item is greater than.
fn pymax(a: Num, b: Num, c: Num) Num {
    var cur = a;
    if (b.fv() > cur.fv()) cur = b;
    if (c.fv() > cur.fv()) cur = c;
    return cur;
}

fn pymin(a: Num, b: Num, c: Num) Num {
    var cur = a;
    if (b.fv() < cur.fv()) cur = b;
    if (c.fv() < cur.fv()) cur = c;
    return cur;
}

const one_third: f64 = @as(f64, 1.0) / @as(f64, 3.0);
const one_sixth: f64 = @as(f64, 1.0) / @as(f64, 6.0);
const two_third: f64 = @as(f64, 2.0) / @as(f64, 3.0);

fn fl(x: f64) Num {
    return Num.of(x);
}

pub fn rgb_to_yiq(r: Num, g: Num, b: Num) Triple {
    const y = 0.30 * r.fv() + 0.59 * g.fv() + 0.11 * b.fv();
    const i = 0.74 * (r.fv() - y) - 0.27 * (b.fv() - y);
    const q = 0.48 * (r.fv() - y) + 0.41 * (b.fv() - y);
    return .{ fl(y), fl(i), fl(q) };
}

pub fn yiq_to_rgb(y: Num, i: Num, q: Num) Triple {
    var r = y.fv() + 0.9468822170900693 * i.fv() + 0.6235565819861433 * q.fv();
    var g = y.fv() - 0.27478764629897834 * i.fv() - 0.6356910791873801 * q.fv();
    var b = y.fv() - 1.1085450346420322 * i.fv() + 1.7090069284064666 * q.fv();
    if (r < 0.0) r = 0.0;
    if (g < 0.0) g = 0.0;
    if (b < 0.0) b = 0.0;
    if (r > 1.0) r = 1.0;
    if (g > 1.0) g = 1.0;
    if (b > 1.0) b = 1.0;
    return .{ fl(r), fl(g), fl(b) };
}

pub fn rgb_to_hls(r: Num, g: Num, b: Num) !Triple {
    const maxc = pymax(r, g, b);
    const minc = pymin(r, g, b);
    const sumc = maxc.add(minc);
    const rangec = maxc.sub(minc);
    const l = sumc.fv() / 2.0;
    if (minc.eq(maxc)) return .{ fl(0.0), fl(l), fl(0.0) };
    const s = if (l <= 0.5)
        try div(rangec, sumc)
    else
        try div(rangec, fl(2.0 - maxc.fv() - minc.fv()));
    const rc = try div(maxc.sub(r), rangec);
    const gc = try div(maxc.sub(g), rangec);
    const bc = try div(maxc.sub(b), rangec);
    var h: f64 = undefined;
    if (r.eq(maxc)) {
        h = bc - gc;
    } else if (g.eq(maxc)) {
        h = 2.0 + rc - bc;
    } else {
        h = 4.0 + gc - rc;
    }
    h = pymod(h / 6.0, 1.0);
    return .{ fl(h), fl(l), fl(s) };
}

pub fn hls_to_rgb(h: Num, l: Num, s: Num) Triple {
    if (s.fv() == 0.0) return .{ l, l, l };
    const m2: Num = if (l.fv() <= 0.5)
        fl(l.fv() * (1.0 + s.fv()))
    else
        l.add(s).sub(l.mul(s));
    const m1 = 2.0 * l.fv() - m2.fv();
    return .{ hue_v(m1, m2, h.fv() + one_third), hue_v(m1, m2, h.fv()), hue_v(m1, m2, h.fv() - one_third) };
}

fn hue_v(m1: f64, m2: Num, hue_in: f64) Num {
    const hue = pymod(hue_in, 1.0);
    if (hue < one_sixth) return fl(m1 + (m2.fv() - m1) * hue * 6.0);
    if (hue < 0.5) return m2;
    if (hue < two_third) return fl(m1 + (m2.fv() - m1) * (two_third - hue) * 6.0);
    return fl(m1);
}

pub fn rgb_to_hsv(r: Num, g: Num, b: Num) !Triple {
    const maxc = pymax(r, g, b);
    const minc = pymin(r, g, b);
    const rangec = maxc.sub(minc);
    const val = maxc;
    if (minc.eq(maxc)) return .{ fl(0.0), fl(0.0), val };
    const s = try div(rangec, maxc);
    const rc = try div(maxc.sub(r), rangec);
    const gc = try div(maxc.sub(g), rangec);
    const bc = try div(maxc.sub(b), rangec);
    var h: f64 = undefined;
    if (r.eq(maxc)) {
        h = bc - gc;
    } else if (g.eq(maxc)) {
        h = 2.0 + rc - bc;
    } else {
        h = 4.0 + gc - rc;
    }
    h = pymod(h / 6.0, 1.0);
    return .{ fl(h), fl(s), val };
}

/// Python `int(x) % 6` for a finite float x (exact, also beyond 2^63).
fn truncMod6(x: f64) i64 {
    const t = @trunc(x);
    if (@abs(t) < 9.0e18) return @mod(@as(i64, @intFromFloat(t)), 6);
    // |t| = m * 2^e with an integer mantissa m.
    const fr = std.math.frexp(@abs(t)); // t = fr.significand * 2^fr.exponent
    const m: u64 = @intFromFloat(std.math.ldexp(fr.significand, 53));
    var r: u64 = m % 6;
    var e: i32 = fr.exponent - 53;
    while (e > 0) : (e -= 1) r = (r * 2) % 6;
    const ri: i64 = @intCast(r);
    return if (t < 0 and ri != 0) 6 - ri else ri;
}

pub fn hsv_to_rgb(h: Num, s: Num, val: Num) !Triple {
    if (s.fv() == 0.0) return .{ val, val, val };
    const h6 = h.fv() * 6.0;
    if (std.math.isNan(h6)) {
        zart.message("cannot convert float NaN to integer", .{});
        return error.ValueError;
    }
    if (std.math.isInf(h6)) {
        zart.message("cannot convert float infinity to integer", .{});
        return error.OverflowError;
    }
    const f = h6 - @trunc(h6);
    const p = val.fv() * (1.0 - s.fv());
    const q = val.fv() * (1.0 - s.fv() * f);
    const t = val.fv() * (1.0 - s.fv() * (1.0 - f));
    return switch (truncMod6(h6)) {
        0 => .{ val, fl(t), fl(p) },
        1 => .{ fl(q), val, fl(p) },
        2 => .{ fl(p), val, fl(t) },
        3 => .{ fl(p), fl(q), val },
        4 => .{ fl(t), fl(p), val },
        else => .{ val, fl(p), fl(q) },
    };
}

test "truncMod6 matches Python for big floats" {
    try std.testing.expectEqual(@as(i64, 1), truncMod6(7.9));
    try std.testing.expectEqual(@as(i64, 5), truncMod6(-7.9)); // int(-7.9) = -7; -7 % 6 = 5
    try std.testing.expectEqual(@as(i64, 0), truncMod6(6e300)); // Python: int(6e300) % 6 == 0
    try std.testing.expectEqual(@as(i64, 0), truncMod6(-1e300)); // Python: int(-1e300) % 6 == 0
}

test "pymod sign follows the divisor" {
    try std.testing.expectEqual(@as(f64, 0.75), pymod(-0.25, 1.0));
    try std.testing.expect(std.math.isNan(pymod(std.math.inf(f64), 1.0)));
}
