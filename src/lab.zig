//! Fixed-point OkLab for the palette quantizer (a port of upstream's
//! clean-room `lab.rs`): sRGB is linearized through a fixed Q16 table, the
//! cube root is a deterministic Newton iteration (no libm), and L, a, b
//! are stored as Q14 integers, so every platform computes the same values.

const std = @import("std");
const simd = @import("simd.zig");

pub const OkLab = struct { l: i32, a: i32, b: i32 };

pub const scale: f32 = 16383.0;
const chroma_bias: f32 = 0.5;
/// The squared distance between black and white, the largest in gamut.
pub const max_dist_sq: i64 = 268_402_689;

pub const srgb_to_linear = [256]u32{
    0, 20, 40, 60, 80, 99, 119, 139, 159, 179, 199, 219, 241, 264, 288, 313,
    340, 367, 396, 427, 458, 491, 526, 562, 599, 637, 677, 718, 761, 805, 851, 898,
    947, 997, 1048, 1101, 1156, 1212, 1270, 1330, 1391, 1453, 1517, 1583, 1651, 1720, 1790, 1863,
    1937, 2013, 2090, 2170, 2250, 2333, 2418, 2504, 2592, 2681, 2773, 2866, 2961, 3058, 3157, 3258,
    3360, 3464, 3570, 3678, 3788, 3900, 4014, 4129, 4247, 4366, 4488, 4611, 4736, 4864, 4993, 5124,
    5257, 5392, 5530, 5669, 5810, 5953, 6099, 6246, 6395, 6547, 6700, 6856, 7014, 7174, 7335, 7500,
    7666, 7834, 8004, 8177, 8352, 8528, 8708, 8889, 9072, 9258, 9445, 9635, 9828, 10022, 10219, 10417,
    10619, 10822, 11028, 11235, 11446, 11658, 11873, 12090, 12309, 12530, 12754, 12980, 13209, 13440, 13673, 13909,
    14146, 14387, 14629, 14874, 15122, 15371, 15623, 15878, 16135, 16394, 16656, 16920, 17187, 17456, 17727, 18001,
    18277, 18556, 18837, 19121, 19407, 19696, 19987, 20281, 20577, 20876, 21177, 21481, 21787, 22096, 22407, 22721,
    23038, 23357, 23678, 24002, 24329, 24658, 24990, 25325, 25662, 26001, 26344, 26688, 27036, 27386, 27739, 28094,
    28452, 28813, 29176, 29542, 29911, 30282, 30656, 31033, 31412, 31794, 32179, 32567, 32957, 33350, 33745, 34143,
    34544, 34948, 35355, 35764, 36176, 36591, 37008, 37429, 37852, 38278, 38706, 39138, 39572, 40009, 40449, 40891,
    41337, 41785, 42236, 42690, 43147, 43606, 44069, 44534, 45002, 45473, 45947, 46423, 46903, 47385, 47871, 48359,
    48850, 49344, 49841, 50341, 50844, 51349, 51858, 52369, 52884, 53401, 53921, 54445, 54971, 55500, 56032, 56567,
    57105, 57646, 58190, 58737, 59287, 59840, 60396, 60955, 61517, 62082, 62650, 63221, 63795, 64372, 64952, 65535,
};

pub inline fn srgbToLinear(c: u8) f32 {
    return @as(f32, @floatFromInt(srgb_to_linear[c])) / 65535.0;
}

/// The nearest sRGB code of each Q16 linear value (ties to the higher code).
const linear_to_srgb8_lut: [65536]u8 = blk: {
    @setEvalBranchQuota(2_000_000);
    var t: [65536]u8 = undefined;
    var lo: usize = 0;
    for (0..65536) |q| {
        while (lo < 255 and srgb_to_linear[lo] < q) lo += 1;
        const hi_code = lo;
        const lo_code = if (lo == 0) 0 else lo - 1;
        const d_hi = @abs(@as(i64, srgb_to_linear[hi_code]) - @as(i64, q));
        const d_lo = @abs(@as(i64, q) - @as(i64, srgb_to_linear[lo_code]));
        t[q] = if (d_lo < d_hi) lo_code else hi_code;
    }
    break :blk t;
};

pub inline fn linearToSrgb8(lin: f32) u8 {
    const q: usize = @intFromFloat(simd.round(simd.clampF(lin, 0.0, 1.0) * 65535.0));
    return linear_to_srgb8_lut[q];
}

fn cbrt(x: f64) f64 {
    if (x == 0.0) return x;
    const ax = @abs(x);
    var y: f64 = @bitCast(@as(u64, @bitCast(ax)) / 3 + 0x2AA0_0000_0000_0000);
    for (0..8) |_| {
        const t = ax / (y * y);
        y = (y + y + t) / 3.0;
    }
    return if (x < 0.0) -y else y;
}

inline fn quantize(v: f32) i32 {
    return @intFromFloat(simd.clampF(simd.round(v * scale), 0.0, scale));
}

pub fn fromRgb(r: u8, g: u8, b: u8) OkLab {
    const lr = srgbToLinear(r);
    const lg = srgbToLinear(g);
    const lb = srgbToLinear(b);
    const l = 0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb;
    const m = 0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb;
    const s = 0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb;
    const l_: f32 = @floatCast(cbrt(l));
    const m_: f32 = @floatCast(cbrt(m));
    const s_: f32 = @floatCast(cbrt(s));
    const big_l = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_;
    const a = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_;
    const bb = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_;
    return .{ .l = quantize(big_l), .a = quantize(a + chroma_bias), .b = quantize(bb + chroma_bias) };
}

pub fn toRgb8(lab: OkLab) [3]u8 {
    const big_l = @as(f32, @floatFromInt(lab.l)) / scale;
    const a = @as(f32, @floatFromInt(lab.a)) / scale - chroma_bias;
    const b = @as(f32, @floatFromInt(lab.b)) / scale - chroma_bias;
    const l_ = big_l + 0.3963377774 * a + 0.2158037573 * b;
    const m_ = big_l - 0.1055613458 * a - 0.0638541728 * b;
    const s_ = big_l - 0.0894841775 * a - 1.2914855480 * b;
    const l = l_ * l_ * l_;
    const m = m_ * m_ * m_;
    const s = s_ * s_ * s_;
    const r = 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s;
    const g = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s;
    const bl = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s;
    return .{ linearToSrgb8(r), linearToSrgb8(g), linearToSrgb8(bl) };
}

pub inline fn distSq(p: OkLab, q: OkLab) i64 {
    const dl: i64 = p.l - q.l;
    const da: i64 = p.a - q.a;
    const db: i64 = p.b - q.b;
    return dl * dl + da * da + db * db;
}

// Upstream's golden values: the same integers on every platform.
test "lab: golden values" {
    const cases = [_]struct { [3]u8, [3]i32 }{
        .{ .{ 0, 0, 0 }, .{ 0, 8192, 8192 } },
        .{ .{ 255, 255, 255 }, .{ 16383, 8192, 8192 } },
        .{ .{ 255, 0, 0 }, .{ 10288, 11875, 10253 } },
        .{ .{ 0, 255, 0 }, .{ 14195, 4360, 11132 } },
        .{ .{ 0, 0, 255 }, .{ 7405, 7660, 3088 } },
        .{ .{ 255, 255, 0 }, .{ 15858, 7022, 11445 } },
        .{ .{ 0, 255, 255 }, .{ 14833, 5743, 7546 } },
        .{ .{ 255, 0, 255 }, .{ 11496, 12690, 5420 } },
    };
    for (cases) |c| {
        const got = fromRgb(c[0][0], c[0][1], c[0][2]);
        try std.testing.expectEqual(c[1], [3]i32{ got.l, got.a, got.b });
    }
    var h: u64 = 0xcbf29ce484222325;
    var r: u16 = 0;
    while (r <= 255) : (r += 5) {
        var g: u16 = 0;
        while (g <= 255) : (g += 5) {
            var b: u16 = 0;
            while (b <= 255) : (b += 5) {
                const lab = fromRgb(@intCast(r), @intCast(g), @intCast(b));
                for ([_]i32{ lab.l, lab.a, lab.b }) |v| {
                    h ^= @as(u64, @intCast(v));
                    h *%= 0x100000001b3;
                }
            }
        }
    }
    try std.testing.expectEqual(@as(u64, 5501793295779600387), h);
    const bits = [_]struct { f64, u64 }{
        .{ 0.5, 0x3fe9_65fe_a53d_6e3c },
        .{ 1e-45, 0x3cd2_03af_9ee7_5615 },
        .{ 1e-20, 0x3e8c_ea94_cb5c_6ff0 },
        .{ 1.1, 0x3ff0_8438_2783_23a4 },
    };
    for (bits) |c| try std.testing.expectEqual(c[1], @as(u64, @bitCast(cbrt(c[0]))));
}

test "lab: sRGB round trips" {
    for (0..256) |c| try std.testing.expectEqual(@as(u8, @intCast(c)), linearToSrgb8(srgbToLinear(@intCast(c))));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, toRgb8(fromRgb(0, 0, 0)));
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, toRgb8(fromRgb(255, 255, 255)));
    try std.testing.expectEqual(@as(u8, 0), linearToSrgb8(-1.0));
    try std.testing.expectEqual(@as(u8, 255), linearToSrgb8(2.0));
}
