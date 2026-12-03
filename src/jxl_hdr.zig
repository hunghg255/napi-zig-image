//! PQ and HLG to SDR sRGB, the way libjxl renders them (`djxl
//! --display_nits`): a port of upstream's `jxl_hdr.rs` (itself a port of
//! libjxl's tone mapping), for files whose output colour space is a PQ or
//! HLG colour enum (RGB or gray). An HDR file with an ICC profile goes
//! through libjxl's colour management instead (see `jxl.zig`).
//!
//! Per pixel, on 16-bit codes in place (`applyU16`) or on f32 codes into
//! 16-bit output (`applyF32`, for float and XYB files, whose codes can be
//! outside [0, 1]):
//! 1. PQ or HLG code -> linear light (65537-entry table; an f32 code outside
//!    [0, 1] through the exact curve, keeping its sign).
//! 2. PQ: Rec. 2408 tone mapping from the intensity target down to 250 nits
//!    (when the target is above 250 nits). HLG: the OOTF for the intensity
//!    target, then the OOTF down to 80 nits. Both scale the pixel by a gain
//!    read from a table indexed by the f32 bits of its luminance.
//! 3. Matrix to linear sRGB (Bradford adaptation for a non-D65 white).
//! 4. Out-of-gamut pixels desaturated towards grey (`gamutMap`).
//! 5. Clip and apply the sRGB curve (65536-entry table on sqrt-spaced input).
//!
//! Upstream's SIMD kernels give the same bits as its scalar reference (no
//! FMA, Rust's float `max`/`min`/`clamp`/`as` semantics), which is what this
//! file reproduces, operation for operation. Math functions are the C
//! library's (`pow`, `powf`, `exp`, `log2f`), as Rust's `f64::powf` etc. are.
//!
//! libjxl (https://github.com/libjxl/libjxl), Copyright (c) the JPEG XL
//! Project Authors, BSD-3-Clause; @napi-rs/image, MIT.

const std = @import("std");

extern "c" fn pow(x: f64, y: f64) f64;
extern "c" fn powf(x: f32, y: f32) f32;
extern "c" fn exp(x: f64) f64;
extern "c" fn log2f(x: f32) f32;

const Matrix = [3][3]f64;

// PQ (SMPTE ST 2084), `TF_PQ_Base`.
const M1: f64 = 2610.0 / 16384.0;
const M2: f64 = (2523.0 / 4096.0) * 128.0;
const C1: f64 = 3424.0 / 4096.0;
const C2: f64 = (2413.0 / 4096.0) * 32.0;
const C3: f64 = (2392.0 / 4096.0) * 32.0;

// HLG (ARIB STD-B67), `TF_HLG_Base`.
const HLG_A: f64 = 0.17883277;
const HLG_B: f64 = 1.0 - 4.0 * HLG_A;
const HLG_C: f64 = 0.5599107295;

const TARGET_PQ_NITS: f32 = 250.0;
const TARGET_HLG_NITS: f32 = 80.0;
const DEFAULT_PQ_NITS: f32 = 10000.0;
const DEFAULT_HLG_NITS: f32 = 1000.0;
const PRESERVE_SATURATION: f32 = 0.1;
const SRGB_LUMINANCE = [3]f32{ 0.2126, 0.7152, 0.0722 };
const MIN_LUMINANCE: f32 = 1e-6;
const MAX_LINEAR: f64 = 1e4;

const GAIN_STEP_BITS: u5 = 7;
const GAIN_MIN_OCTAVE: i32 = -30;
const GAIN_MAX_OCTAVE: i32 = 6;
const GAIN_LEN: usize = @as(usize, @intCast(GAIN_MAX_OCTAVE - GAIN_MIN_OCTAVE)) << GAIN_STEP_BITS;
const GAIN_MIN_BITS: u32 = @as(u32, @intCast(127 + GAIN_MIN_OCTAVE)) << 23;
const GAIN_FRACTION_BITS: u5 = 23 - GAIN_STEP_BITS;

const GRAY_TABLE_MIN_PIXELS: usize = 65536;

// --- Rust float semantics -------------------------------------------------------

/// `f32::max` / `f32::min`: a NaN operand gives the other one (as `@max`).
inline fn fmax(a: f32, b: f32) f32 {
    return @max(a, b);
}
inline fn fmin(a: f32, b: f32) f32 {
    return @min(a, b);
}

/// `f32::clamp`: NaN stays NaN.
inline fn clamp(v: f32, lo: f32, hi: f32) f32 {
    if (std.math.isNan(v)) return v;
    return if (v < lo) lo else if (v > hi) hi else v;
}

/// `v as u16`: saturating, NaN -> 0.
inline fn toU16(v: f32) u16 {
    if (!(v > 0)) return 0;
    if (v >= 65535) return 65535;
    return @intFromFloat(v);
}

/// `round_ties_even` for 0 <= v < 2^23 (the default rounding mode does it).
inline fn roundEven(v: f32) f32 {
    const magic: f32 = 8388608.0;
    var x = v + magic;
    std.mem.doNotOptimizeAway(&x);
    return x - magic;
}

// --- curves -----------------------------------------------------------------------

/// `TF_PQ_Base::DisplayFromEncoded` (display intensity target 1): code -> nits.
fn pqNitsFromEncoded(e: f64) f64 {
    if (e <= 0) return 0;
    const xp = pow(e, 1.0 / M2);
    const num = @max(xp - C1, 0.0);
    const den = C2 - C3 * xp;
    if (den <= 0) return std.math.inf(f64);
    return pow(num / den, 1.0 / M1) * 10000.0;
}

fn pqLinearFromEncoded(e: f64) f64 {
    return pqNitsFromEncoded(e) / 10000.0;
}

/// `TF_PQ_Base::EncodedFromDisplay`: nits -> code.
fn pqEncodedFromNits(nits: f32) f32 {
    if (nits <= 0) return 0;
    const xp = pow(@as(f64, nits) * (1.0 / 10000.0), M1);
    return @floatCast(pow((C1 + xp * C2) / (1.0 + xp * C3), M2));
}

/// `TF_HLG_Base::InvOETF`: code -> scene light in [0, 1].
fn hlgSceneFromEncoded(e: f64) f64 {
    if (e <= 0) return 0;
    if (e <= 0.5) return e * e * (1.0 / 3.0);
    return (exp((e - HLG_C) / HLG_A) + HLG_B) * (1.0 / 12.0);
}

fn srgbOetf(v: f64) f64 {
    return if (v <= 0.0031308) 12.92 * v else 1.055 * pow(v, 1.0 / 2.4) - 0.055;
}

// --- shared tables ------------------------------------------------------------------

const DecodeTable = [65537]f32;

const Tables = struct {
    pq: ?*DecodeTable = null,
    hlg: ?*DecodeTable = null,
    srgb: ?*[65536]u16 = null,
};

var tables: Tables = .{};
var tables_mutex: std.Io.Mutex = .init;
const io = std.Io.Threaded.global_single_threaded.io();

fn buildDecodeTable(decode: *const fn (f64) f64) !*DecodeTable {
    const t = try std.heap.page_allocator.create(DecodeTable);
    for (t[0..65536], 0..) |*v, code| v.* = @floatCast(decode(@as(f64, @floatFromInt(code)) / 65535.0));
    t[65536] = t[65535];
    return t;
}

fn buildSrgbTable() !*[65536]u16 {
    const t = try std.heap.page_allocator.create([65536]u16);
    for (t, 0..) |*v, i| {
        const s = @as(f64, @floatFromInt(i)) / 65535.0;
        v.* = @intFromFloat(@round(srgbOetf(s * s) * 65535.0));
    }
    return t;
}

/// The process-wide tables, built on first use (they are never freed).
fn getTables(pq: bool) !struct { *const DecodeTable, *const [65536]u16 } {
    tables_mutex.lockUncancelable(io);
    defer tables_mutex.unlock(io);
    if (pq and tables.pq == null) tables.pq = try buildDecodeTable(&pqLinearFromEncoded);
    if (!pq and tables.hlg == null) tables.hlg = try buildDecodeTable(&hlgSceneFromEncoded);
    if (tables.srgb == null) tables.srgb = try buildSrgbTable();
    return .{ if (pq) tables.pq.? else tables.hlg.?, tables.srgb.? };
}

// --- tone mapping -------------------------------------------------------------------

/// `Rec2408ToneMapperBase` from `[0, source_peak]` to `[0, target_peak]` nits.
const Rec2408 = struct {
    source_peak: f32,
    target_peak: f32,
    pq_min: f32,
    pq_range: f32,
    inv_pq_range: f32,
    min_lum: f32,
    max_lum: f32,
    ks: f32,
    inv_one_minus_ks: f32,
    normalizer: f32,
    inv_target_peak: f32,

    fn init(source_peak: f32, target_peak: f32) Rec2408 {
        const pq_min = pqEncodedFromNits(0);
        const pq_max = pqEncodedFromNits(source_peak);
        const pq_range = pq_max - pq_min;
        const inv_pq_range = 1.0 / pq_range;
        const min_lum = (pqEncodedFromNits(0) - pq_min) * inv_pq_range;
        const max_lum = (pqEncodedFromNits(target_peak) - pq_min) * inv_pq_range;
        const ks = 1.5 * max_lum - 0.5;
        return .{
            .source_peak = source_peak,
            .target_peak = target_peak,
            .pq_min = pq_min,
            .pq_range = pq_range,
            .inv_pq_range = inv_pq_range,
            .min_lum = min_lum,
            .max_lum = max_lum,
            .ks = ks,
            .inv_one_minus_ks = 1.0 / fmax(1.0 - ks, 1e-6),
            .normalizer = source_peak / target_peak,
            .inv_target_peak = 1.0 / target_peak,
        };
    }

    fn spline(self: *const Rec2408, b: f32) f32 {
        const t = (b - self.ks) * self.inv_one_minus_ks;
        const t2 = t * t;
        const t3 = t2 * t;
        return (2.0 * t3 - 3.0 * t2 + 1.0) * self.ks + (t3 - 2.0 * t2 + t) * (1.0 - self.ks) + (-2.0 * t3 + 3.0 * t2) * self.max_lum;
    }

    fn newLuminance(self: *const Rec2408, luminance: f32) f32 {
        const normalized_pq = fmin((pqEncodedFromNits(luminance) - self.pq_min) * self.inv_pq_range, 1.0);
        const e2 = if (normalized_pq < self.ks) normalized_pq else self.spline(normalized_pq);
        const one_minus_e2 = 1.0 - e2;
        const one_minus_e2_2 = one_minus_e2 * one_minus_e2;
        const e3 = self.min_lum * one_minus_e2_2 * one_minus_e2_2 + e2;
        const e4 = e3 * self.pq_range + self.pq_min;
        const d4: f32 = @floatCast(pqNitsFromEncoded(e4));
        return clamp(d4, 0, self.target_peak);
    }

    fn multiplier(self: *const Rec2408, y: f32) f32 {
        const luminance = self.source_peak * y;
        return self.newLuminance(luminance) / fmax(luminance, MIN_LUMINANCE) * self.normalizer;
    }

    fn cap(self: *const Rec2408, y: f32) f32 {
        return self.newLuminance(self.source_peak * y) * self.inv_target_peak;
    }
};

/// `GamutMapScalar`.
fn gamutMap(rgb: *[3]f32, lum: [3]f32, preserve_saturation: f32) void {
    const luminance = lum[0] * rgb[0] + lum[1] * rgb[1] + lum[2] * rgb[2];
    var gray_mix_saturation: f32 = 0;
    var gray_mix_luminance: f32 = 0;
    for (rgb.*) |val| {
        const val_minus_gray = val - luminance;
        const inv_val_minus_gray = 1.0 / (if (val_minus_gray == 0) 1.0 else val_minus_gray);
        const val_over_val_minus_gray = val * inv_val_minus_gray;
        if (val_minus_gray < 0) gray_mix_saturation = fmax(gray_mix_saturation, val_over_val_minus_gray);
        gray_mix_luminance = fmax(gray_mix_luminance, if (val_minus_gray <= 0) gray_mix_saturation else val_over_val_minus_gray - inv_val_minus_gray);
    }
    const gray_mix = clamp(preserve_saturation * (gray_mix_saturation - gray_mix_luminance) + gray_mix_luminance, 0, 1);
    for (rgb) |*val| val.* += gray_mix * (luminance - val.*);
    const normalizer = 1.0 / fmax(fmax(fmax(rgb[0], rgb[1]), rgb[2]), 1.0);
    for (rgb) |*val| val.* *= normalizer;
}

/// The gain of `HlgOOTF::Apply` for each exponent in turn; an exponent
/// within 0.01 of 0 is skipped, like `apply_ootf_`.
fn hlgGain(exponents: [2]f32, y_in: f32) f32 {
    var y = y_in;
    var g: f32 = 1;
    for (exponents) |exponent| {
        if (exponent < -0.01 or 0.01 < exponent) {
            const ratio = fmin(powf(y, exponent), 1e9);
            g *= ratio;
            y *= ratio;
        }
    }
    return g;
}

fn mul3(a: Matrix, b: Matrix) Matrix {
    var r: Matrix = undefined;
    for (0..3) |i| for (0..3) |j| {
        r[i][j] = a[i][0] * b[0][j] + a[i][1] * b[1][j] + a[i][2] * b[2][j];
    };
    return r;
}

fn mul3Vec(m: Matrix, v: [3]f64) [3]f64 {
    var r: [3]f64 = undefined;
    for (0..3) |i| r[i] = m[i][0] * v[0] + m[i][1] * v[1] + m[i][2] * v[2];
    return r;
}

fn det3(m: Matrix) f64 {
    return m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) -
        m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]) +
        m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0]);
}

fn inv3(m: Matrix) Matrix {
    const det = det3(m);
    var r: Matrix = undefined;
    for (0..3) |i| for (0..3) |j| {
        const a = (j + 1) % 3;
        const b = (j + 2) % 3;
        const c = (i + 1) % 3;
        const d = (i + 2) % 3;
        r[i][j] = (m[a][c] * m[b][d] - m[a][d] * m[b][c]) / det;
    };
    return r;
}

fn xyToXyz(xy: [2]f64) [3]f64 {
    return .{ xy[0] / xy[1], 1.0, (1.0 - xy[0] - xy[1]) / xy[1] };
}

/// Linear RGB -> XYZ (`PrimariesToXYZ`); null for singular primaries.
fn rgbToXyz(primaries: [3][2]f64, white: [2]f64) ?Matrix {
    var m: Matrix = undefined;
    for (0..3) |r| for (0..3) |c| {
        const x = primaries[c][0];
        const y = primaries[c][1];
        m[r][c] = ([3]f64{ x, y, 1.0 - x - y })[r];
    };
    if (@abs(det3(m)) < 1e-10) return null;
    const scale = mul3Vec(inv3(m), xyToXyz(white));
    var out: Matrix = undefined;
    for (0..3) |r| for (0..3) |c| {
        out[r][c] = m[r][c] * scale[c];
    };
    return out;
}

fn bradford(from_xy: [2]f64, to_xy: [2]f64) Matrix {
    const B: Matrix = .{ .{ 0.8951, 0.2664, -0.1614 }, .{ -0.7502, 1.7135, 0.0367 }, .{ 0.0389, -0.0685, 1.0296 } };
    const from = mul3Vec(B, xyToXyz(from_xy));
    const to = mul3Vec(B, xyToXyz(to_xy));
    const diag: Matrix = .{ .{ to[0] / from[0], 0, 0 }, .{ 0, to[1] / from[1], 0 }, .{ 0, 0, to[2] / from[2] } };
    return mul3(inv3(B), mul3(diag, B));
}

const Curve = union(enum) {
    tone_map: Rec2408,
    gain: [2]f32,
    none,
};

pub const Transfer = enum { pq, hlg };

/// What the decoder says about the codes it wrote.
pub const Params = struct {
    transfer: Transfer,
    gray: bool,
    /// The white point and the red, green and blue primaries (CIE xy).
    white: [2]f64 = .{ 0.3127, 0.329 },
    primaries: [6]f64 = .{ 0, 0, 0, 0, 0, 0 },
    intensity_target: f32,
    /// XYB file: libjxl wrote HLG through its inverse OOTF.
    xyb: bool,
};

/// PQ or HLG codes -> 16-bit sRGB. Build it once per image with `init`.
pub const HdrToSrgb = struct {
    decode: *const DecodeTable,
    encode_table: *const [65536]u16,
    decode_exact: *const fn (f64) f64,
    scale: f32,
    lum: [3]f32,
    to_srgb: ?[3][3]f32,
    curve: Curve,
    gain: [GAIN_LEN]f32,

    /// null when the primaries give no finite matrix (singular primaries).
    pub fn init(self: *HdrToSrgb, p: Params) error{OutOfMemory}!bool {
        const pq = p.transfer == .pq;
        const intensity_target: f32 = if (std.math.isFinite(p.intensity_target) and p.intensity_target > 0)
            p.intensity_target
        else if (pq) DEFAULT_PQ_NITS else DEFAULT_HLG_NITS;

        // (jxl-rs gives the coordinates as f32.)
        const f = struct {
            fn f(v: f64) f64 {
                return @as(f32, @floatCast(v));
            }
        }.f;
        if (p.gray) {
            self.lum = .{ 1, 0, 0 };
            self.to_srgb = null;
        } else {
            const white = [2]f64{ f(p.white[0]), f(p.white[1]) };
            const prim = [3][2]f64{ .{ f(p.primaries[0]), f(p.primaries[1]) }, .{ f(p.primaries[2]), f(p.primaries[3]) }, .{ f(p.primaries[4]), f(p.primaries[5]) } };
            var to_xyz = rgbToXyz(prim, white) orelse return false;
            const d65 = [2]f64{ f(0.3127), f(0.329) };
            const srgb = rgbToXyz(.{ .{ 0.64, 0.33 }, .{ 0.30, 0.60 }, .{ 0.15, 0.06 } }, d65).?;
            if (@abs(white[0] - d65[0]) > 1e-6 or @abs(white[1] - d65[1]) > 1e-6) to_xyz = mul3(bradford(white, d65), to_xyz);
            const m = mul3(inv3(srgb), to_xyz);
            for (0..3) |r| for (0..3) |c| {
                if (!std.math.isFinite(m[r][c]) or !std.math.isFinite(to_xyz[r][c])) return false;
            };
            var m32: [3][3]f32 = undefined;
            for (0..3) |r| for (0..3) |c| {
                m32[r][c] = @floatCast(m[r][c]);
            };
            self.lum = .{ @floatCast(to_xyz[1][0]), @floatCast(to_xyz[1][1]), @floatCast(to_xyz[1][2]) };
            self.to_srgb = m32;
        }

        @memset(&self.gain, 1.0);
        const t = try getTables(pq);
        self.decode = t[0];
        self.encode_table = t[1];
        if (pq) {
            // `stage_tone_mapping.cc`: PQ is only tone mapped down, never up.
            if (intensity_target > TARGET_PQ_NITS) {
                const tone_map = Rec2408.init(intensity_target, TARGET_PQ_NITS);
                for (&self.gain, 0..) |*v, i| v.* = tone_map.multiplier(gainAt(i));
                self.curve = .{ .tone_map = tone_map };
            } else self.curve = .none;
            self.decode_exact = &pqLinearFromEncoded;
            self.scale = 10000.0 / intensity_target;
        } else {
            // `HlgOOTF::FromSceneLight(intensity_target)`, then
            // `HlgOOTF(intensity_target, 80)`. For an XYB file libjxl wrote
            // the codes through `HlgOOTF::ToSceneLight`, which this undoes;
            // where libjxl skipped that inverse (its exponent within 0.01 of
            // 0), the forward OOTF is skipped too.
            const inverse_skipped = p.xyb and blk: {
                const inv_exponent = (1.0 / 1.2) * powf(1.111, -log2f(intensity_target / 1000.0)) - 1.0;
                break :blk !(inv_exponent < -0.01 or 0.01 < inv_exponent);
            };
            const exponents = [2]f32{
                if (inverse_skipped) 0 else 1.2 * powf(1.111, log2f(intensity_target / 1000.0)) - 1.0,
                powf(1.111, log2f(TARGET_HLG_NITS / intensity_target)) - 1.0,
            };
            for (&self.gain, 0..) |*v, i| v.* = hlgGain(exponents, gainAt(i));
            self.curve = .{ .gain = exponents };
            self.decode_exact = &hlgSceneFromEncoded;
            self.scale = 1.0;
        }
        return true;
    }

    fn gainAt(i: usize) f32 {
        return @bitCast(GAIN_MIN_BITS + (@as(u32, @intCast(i)) << GAIN_FRACTION_BITS));
    }

    /// Linear interpolation in the gain table, by the f32 bits of `y`.
    inline fn gainOf(self: *const HdrToSrgb, y: f32) f32 {
        if (std.math.isNan(y) or y <= @as(f32, @bitCast(GAIN_MIN_BITS))) return self.gain[0];
        const offset = @as(u32, @bitCast(y)) - GAIN_MIN_BITS;
        const i: usize = offset >> GAIN_FRACTION_BITS;
        if (i + 1 >= GAIN_LEN) return self.gainExact(y);
        const fraction = @as(f32, @floatFromInt(offset & ((@as(u32, 1) << GAIN_FRACTION_BITS) - 1))) * (1.0 / @as(f32, @floatFromInt(@as(u32, 1) << GAIN_FRACTION_BITS)));
        const g0 = self.gain[i];
        return g0 + (self.gain[i + 1] - g0) * fraction;
    }

    fn gainExact(self: *const HdrToSrgb, y: f32) f32 {
        return switch (self.curve) {
            .tone_map => |*tm| tm.multiplier(y),
            .gain => |e| hlgGain(e, y),
            .none => 1.0,
        };
    }

    inline fn toneMap(self: *const HdrToSrgb, rgb: [3]f32, y: f32) [3]f32 {
        switch (self.curve) {
            .tone_map => |*tm| if (y * tm.source_peak <= MIN_LUMINANCE) {
                const c = tm.cap(y);
                return .{ c, c, c };
            },
            .gain => {},
            .none => return rgb,
        }
        const g = self.gainOf(y);
        return .{ rgb[0] * g, rgb[1] * g, rgb[2] * g };
    }

    inline fn encode(self: *const HdrToSrgb, v: f32) u16 {
        return self.encode_table[toU16(@sqrt(clamp(v, 0, 1)) * 65535.0 + 0.5)];
    }

    inline fn rgbToSrgb(self: *const HdrToSrgb, m: *const [3][3]f32, rgb_in: [3]f32) [3]u16 {
        const lum = self.lum;
        const y = lum[0] * rgb_in[0] + lum[1] * rgb_in[1] + lum[2] * rgb_in[2];
        const rgb = self.toneMap(rgb_in, y);
        var srgb: [3]f32 = undefined;
        for (0..3) |c| srgb[c] = m[c][0] * rgb[0] + m[c][1] * rgb[1] + m[c][2] * rgb[2];
        const max = fmax(fmax(srgb[0], srgb[1]), srgb[2]);
        const min = fmin(fmin(srgb[0], srgb[1]), srgb[2]);
        if (max > 1.0 or min < 0.0) gamutMap(&srgb, SRGB_LUMINANCE, PRESERVE_SATURATION);
        return .{ self.encode(srgb[0]), self.encode(srgb[1]), self.encode(srgb[2]) };
    }

    inline fn grayToSrgb(self: *const HdrToSrgb, v: f32) u16 {
        return self.encode(self.toneMap(.{ v, v, v }, v * self.lum[0])[0]);
    }

    /// Converts interleaved 16-bit PQ/HLG samples to sRGB in place.
    /// `channels`: 1 or 2 (gray, with alpha), 3 or 4 (RGB, with alpha).
    pub fn applyU16(self: *const HdrToSrgb, pixels: []u16, channels: usize) void {
        const n = pixels.len / channels;
        if (self.to_srgb) |*m| {
            for (0..n) |i| {
                const p = pixels[i * channels ..][0..3];
                p.* = self.rgbToSrgb(m, .{ self.decode[p[0]] * self.scale, self.decode[p[1]] * self.scale, self.decode[p[2]] * self.scale });
            }
        } else if (n >= GRAY_TABLE_MIN_PIXELS) {
            // Gray: the result depends on the one code, so convert each code once.
            const table = std.heap.page_allocator.create([65536]u16) catch {
                for (0..n) |i| pixels[i * channels] = self.grayToSrgb(self.decode[pixels[i * channels]] * self.scale);
                return;
            };
            defer std.heap.page_allocator.destroy(table);
            for (table, 0..) |*v, code| v.* = self.grayToSrgb(self.decode[code] * self.scale);
            for (0..n) |i| pixels[i * channels] = table[pixels[i * channels]];
        } else {
            for (0..n) |i| pixels[i * channels] = self.grayToSrgb(self.decode[pixels[i * channels]] * self.scale);
        }
    }

    inline fn decodeF32(self: *const HdrToSrgb, v: f32) f32 {
        if (v >= 0 and v <= 1) return self.decode[@intFromFloat(roundEven(v * 65535.0))] * self.scale;
        // libjxl's u16 output holds 0 for NaN.
        if (std.math.isNan(v)) return 0;
        const linear: f32 = @floatCast(@min(self.decode_exact(@abs(@as(f64, v))), MAX_LINEAR));
        return std.math.copysign(linear, v) * self.scale;
    }

    inline fn alphaU16(v: f32) u16 {
        if (std.math.isNan(v)) return 0;
        return @intFromFloat(roundEven(clamp(v, 0, 1) * 65535.0));
    }

    /// `applyU16` for interleaved f32 codes, written to `output` (same
    /// length). A code in [0, 1] is rounded to the 16-bit code first (as a
    /// u16 decode holds it); one outside keeps its sign and size.
    pub fn applyF32(self: *const HdrToSrgb, pixels: []const f32, output: []u16, channels: usize) void {
        const n = pixels.len / channels;
        if (self.to_srgb) |*m| {
            for (0..n) |i| {
                const p = pixels[i * channels ..];
                const o = output[i * channels ..];
                o[0..3].* = self.rgbToSrgb(m, .{ self.decodeF32(p[0]), self.decodeF32(p[1]), self.decodeF32(p[2]) });
                if (channels == 4) o[3] = alphaU16(p[3]);
            }
        } else {
            for (0..n) |i| {
                const p = pixels[i * channels ..];
                const o = output[i * channels ..];
                o[0] = self.grayToSrgb(self.decodeF32(p[0]));
                if (channels == 2) o[1] = alphaU16(p[1]);
            }
        }
    }
};

fn testHdr(transfer: Transfer, gray: bool, target: f32, xyb: bool) !*HdrToSrgb {
    const h = try std.testing.allocator.create(HdrToSrgb);
    errdefer std.testing.allocator.destroy(h);
    const ok = try h.init(.{ .transfer = transfer, .gray = gray, .primaries = .{ 0.708, 0.292, 0.170, 0.797, 0.131, 0.046 }, .intensity_target = target, .xyb = xyb });
    try std.testing.expect(ok);
    return h;
}

test "PQ round trip" {
    for ([_]f32{ 0.01, 1.0, 100.0, 203.0, 250.0, 1000.0, 10000.0 }) |nits| {
        const back: f32 = @floatCast(pqNitsFromEncoded(pqEncodedFromNits(nits)));
        try std.testing.expect(@abs(back - nits) <= nits * 1e-4);
    }
    try std.testing.expect(@abs(pqEncodedFromNits(250.0) - 0.6025592) < 1e-6);
}

test "gamut map" {
    var rgb = [3]f32{ 0.2, 0.5, 0.9 };
    gamutMap(&rgb, SRGB_LUMINANCE, 0.1);
    try std.testing.expectEqual([3]f32{ 0.2, 0.5, 0.9 }, rgb);
    rgb = .{ 1.4, -0.2, 0.1 };
    gamutMap(&rgb, SRGB_LUMINANCE, 0.1);
    for (rgb) |v| try std.testing.expect(v >= 0 and v <= 1);
}

test "PQ ramp is monotonic and neutral" {
    for ([_]struct { bool, usize }{ .{ false, 3 }, .{ true, 1 } }) |c| {
        const hdr = try testHdr(.pq, c[0], 10000, false);
        defer std.testing.allocator.destroy(hdr);
        var pixels: [256 * 3]u16 = undefined;
        for (0..256) |x| for (0..c[1]) |k| {
            pixels[x * c[1] + k] = @intCast(x * 257);
        };
        hdr.applyU16(pixels[0 .. 256 * c[1]], c[1]);
        try std.testing.expectEqual(@as(u16, 0), pixels[0]);
        try std.testing.expectEqual(@as(u16, 65535), pixels[255 * c[1]]);
        for (1..256) |x| try std.testing.expect(pixels[x * c[1]] >= pixels[(x - 1) * c[1]]);
    }
}

test "f32 codes in [0, 1] match the u16 path; outside keeps sign and size" {
    for ([_]Transfer{ .pq, .hlg }) |tf| {
        const hdr = try testHdr(tf, false, 1000, false);
        defer std.testing.allocator.destroy(hdr);
        var expected: [9363 * 3]u16 = undefined;
        var floats: [9363 * 3]f32 = undefined;
        var n: usize = 0;
        var code: u32 = 0;
        while (code <= 65535) : (code += 7) {
            const c: u16 = @intCast(code);
            for ([3]u16{ c, 65535 - c, c / 2 }) |v| {
                expected[n] = v;
                floats[n] = @as(f32, @floatFromInt(v)) / 65535.0;
                n += 1;
            }
        }
        hdr.applyU16(expected[0..n], 3);
        var actual: [9363 * 3]u16 = undefined;
        hdr.applyF32(floats[0..n], actual[0..n], 3);
        try std.testing.expectEqualSlices(u16, expected[0..n], actual[0..n]);

        var out: [9]u16 = undefined;
        hdr.applyF32(&.{ 1.0, 0.6, 0.3, 1.1, 0.6, 0.3, 0.5, -0.05, 0.2 }, &out, 3);
        try std.testing.expect(!std.mem.eql(u16, out[0..3], out[3..6]));
        var clipped: [3]u16 = undefined;
        hdr.applyF32(&.{ 0.5, 0.0, 0.2 }, &clipped, 3);
        try std.testing.expect(!std.mem.eql(u16, out[6..9], &clipped));
        var out4: [8]u16 = undefined;
        hdr.applyF32(&.{ std.math.floatMax(f32), 3.0, -std.math.inf(f32), 0.5, std.math.nan(f32), 1.0, 2.0, 1.5 }, &out4, 4);
        try std.testing.expectEqual(@as(u16, 32768), out4[3]);
        try std.testing.expectEqual(@as(u16, 65535), out4[7]);
    }
}

test "primaries with zero y give a finite matrix" {
    const zero = rgbToXyz(.{ .{ 0.7347, 0.2653 }, .{ 0.1596, 0.8404 }, .{ 0.0366, 0.0 } }, .{ 0.3127, 0.329 }).?;
    const near = rgbToXyz(.{ .{ 0.7347, 0.2653 }, .{ 0.1596, 0.8404 }, .{ 0.0366, 1e-6 } }, .{ 0.3127, 0.329 }).?;
    for (0..3) |r| for (0..3) |c| {
        try std.testing.expect(std.math.isFinite(zero[r][c]));
        try std.testing.expect(@abs(zero[r][c] - near[r][c]) < 1e-5);
    };
    try std.testing.expect(rgbToXyz(.{ .{ 0.2, 0.2 }, .{ 0.4, 0.4 }, .{ 0.3, 0.3 } }, .{ 1.0 / 3.0, 1.0 / 3.0 }) == null);
}

test "alpha untouched; Rec.2020 red desaturated, not clipped" {
    const hdr = try testHdr(.hlg, false, std.math.nan(f32), false);
    defer std.testing.allocator.destroy(hdr);
    var pixels = [_]u16{ 65535, 0, 0, 1234, 30000, 30000, 30000, 0 };
    hdr.applyU16(&pixels, 4);
    try std.testing.expectEqual(@as(u16, 1234), pixels[3]);
    try std.testing.expectEqual(@as(u16, 0), pixels[7]);
    try std.testing.expect(pixels[1] > 0 and pixels[2] > 0);
}
