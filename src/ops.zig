//! Pixel operations with image-rs 0.25 semantics (rounding and clamping
//! included), and upstream's own alpha-preserving variants. Each takes an
//! image and returns a new one (or works in place where noted); every
//! color type is handled, through comptime specialisation.

const std = @import("std");
const libm = @import("libm.zig");
const image = @import("image.zig");
const simd = @import("simd.zig");
const Image = image.Image;
const ColorType = image.ColorType;

pub const Error = image.Error;

/// Rust's `as` from a float to an integer: truncation toward zero,
/// saturating, NaN to 0.
pub inline fn satCast(comptime T: type, v: anytype) T {
    if (T == f32) return @floatCast(v);
    const F = @TypeOf(v);
    if (std.math.isNan(v)) return 0;
    if (v <= @as(F, @floatFromInt(std.math.minInt(T)))) return std.math.minInt(T);
    if (v >= @as(F, @floatFromInt(std.math.maxInt(T)))) return std.math.maxInt(T);
    return @intFromFloat(v);
}

/// `v.round()` then `as T` (image-rs `FloatNearest` / Rust `round()`:
/// halves away from zero).
pub inline fn roundCast(comptime T: type, v: anytype) T {
    if (T == f32) return @floatCast(v);
    return satCast(T, round(v));
}

const is_wasm = @import("builtin").cpu.arch.isWasm();

/// `@round` (halves away from zero). WebAssembly has no such instruction
/// (`nearest` rounds halves to even) and LLVM calls `roundf` there; a
/// truncation and two compares give the same value for every input
/// (`v - @trunc(v)` is exact). Elsewhere `@round` as is.
pub inline fn round(v: anytype) @TypeOf(v) {
    if (!is_wasm) return @round(v);
    const t = @trunc(v);
    const d = v - t;
    return if (d >= 0.5) t + 1 else if (d <= -0.5) t - 1 else t;
}

/// `std.math.clamp(v, lo, hi)` of a float with `lo <= hi`, for a result
/// that is then converted to an integer. On WebAssembly `@min` / `@max` of
/// floats are calls to `fminf` / `fmaxf` (the instructions propagate NaN);
/// these compares give the same value (a NaN `v` gives `hi`, as
/// `@max(lo, @min(v, hi))` does), up to the sign of a zero.
pub inline fn clampF(v: anytype, lo: @TypeOf(v), hi: @TypeOf(v)) @TypeOf(v) {
    if (!is_wasm) return std.math.clamp(v, lo, hi);
    const m = if (v < hi) v else hi;
    return if (m > lo) m else lo;
}

pub fn maxValue(comptime T: type) T {
    return if (T == f32) 1.0 else std.math.maxInt(T);
}

pub inline fn toF32(v: anytype) f32 {
    return switch (@TypeOf(v)) {
        f32 => v,
        else => @floatFromInt(v),
    };
}

// --- geometry -----------------------------------------------------------------

pub const Transform = enum { flip_h, flip_v, rotate90, rotate180, rotate270 };

/// image-rs `fliph` / `flipv` / `rotate90` (clockwise) / `rotate180` /
/// `rotate270`.
pub fn transform(src: Image, t: Transform) Error!Image {
    const swap = t == .rotate90 or t == .rotate270;
    var out = try Image.init(if (swap) src.height else src.width, if (swap) src.width else src.height, src.color);
    switch (src.color.bytesPerPixel()) {
        inline 1, 2, 3, 4, 6, 8, 12, 16 => |bpp| transformPixels(bpp, src, &out, t),
        else => unreachable,
    }
    return out;
}

fn transformPixels(comptime bpp: usize, src: Image, out: *Image, t: Transform) void {
    const P = [bpp]u8;
    const w = src.width;
    const h = src.height;
    const s: []const P = @as([*]const P, @ptrCast(src.data.ptr))[0 .. @as(usize, w) * h];
    const d: []P = @as([*]P, @ptrCast(out.data.ptr))[0 .. @as(usize, w) * h];
    switch (t) {
        .flip_h => for (0..h) |y| {
            const row = s[y * w ..][0..w];
            const dst = d[y * w ..][0..w];
            for (0..w) |x| dst[w - 1 - x] = row[x];
        },
        .flip_v => for (0..h) |y| {
            @memcpy(d[(h - 1 - y) * w ..][0..w], s[y * w ..][0..w]);
        },
        .rotate180 => for (0..h) |y| {
            const row = s[y * w ..][0..w];
            const dst = d[(h - 1 - y) * w ..][0..w];
            for (0..w) |x| dst[w - 1 - x] = row[x];
        },
        // Blocked transposes: rows of the source are read in tiles so the
        // scattered writes stay in cache.
        .rotate90, .rotate270 => {
            const nw: usize = h; // output width
            const tile = 32;
            var y0: usize = 0;
            while (y0 < h) : (y0 += tile) {
                var x0: usize = 0;
                while (x0 < w) : (x0 += tile) {
                    for (y0..@min(y0 + tile, h)) |y| {
                        for (x0..@min(x0 + tile, w)) |x| {
                            // rotate90: (x, y) -> (h - 1 - y, x)
                            // rotate270: (x, y) -> (y, w - 1 - x)
                            const dst = if (t == .rotate90) x * nw + (h - 1 - y) else (w - 1 - x) * nw + y;
                            d[dst] = s[y * w + x];
                        }
                    }
                }
            }
        },
    }
}

/// image-rs `crop_imm`: the rectangle is clamped to the image.
pub fn crop(src: Image, x_: u32, y_: u32, w_: u32, h_: u32) Error!Image {
    const x = @min(x_, src.width);
    const y = @min(y_, src.height);
    const w = @min(w_, src.width - x);
    const h = @min(h_, src.height - y);
    var out = try Image.init(w, h, src.color);
    const bpp = src.color.bytesPerPixel();
    const row_len = @as(usize, w) * bpp;
    for (0..h) |j| {
        const from = (@as(usize, y) + j) * src.stride() + @as(usize, x) * bpp;
        @memcpy(out.data[j * row_len ..][0..row_len], src.data[from..][0..row_len]);
    }
    return out;
}

// --- color --------------------------------------------------------------------

/// image-rs `DynamicImage::grayscale`: L / LA of the same depth (gray f32
/// RGB(A) for float images).
pub fn grayscale(src: Image) Error!Image {
    return switch (src.color) {
        .L8, .L16 => src.clone(),
        .Rgb8 => image.convert(src, .L8),
        .Rgba8, .La8 => image.convert(src, .La8),
        .Rgb16 => image.convert(src, .L16),
        .Rgba16, .La16 => image.convert(src, .La16),
        .Rgb32F, .Rgba32F => blk: {
            var out = try src.clone();
            const c: usize = src.color.channels();
            const s = out.samples(f32);
            var i: usize = 0;
            while (i < s.len) : (i += c) {
                const l = image.luma(f32, s[i], s[i + 1], s[i + 2]);
                s[i] = l;
                s[i + 1] = l;
                s[i + 2] = l;
            }
            break :blk out;
        },
    };
}

/// Applies `f` to every color sample (not alpha), in place.
fn mapColor(img: *Image, comptime f: anytype, ctx: anytype) void {
    switch (img.color) {
        inline else => |ct| {
            const T = comptime ct.Sample();
            const n = comptime ct.channels();
            const color_n = comptime if (ct.hasAlpha()) n - 1 else n;
            const s = img.samples(T);
            var i: usize = 0;
            while (i < s.len) : (i += n) {
                inline for (0..color_n) |c| s[i + c] = f(T, s[i + c], ctx);
            }
        },
    }
}

/// image-rs `invert` (alpha untouched), in place.
pub fn invert(img: *Image) void {
    // 8-bit: a vectorized `255 - c` over whole pixels with alpha kept.
    if (img.color == .Rgba8) {
        const V = @Vector(32, u8);
        const mask: V = comptime blk: {
            var m: [32]u8 = undefined;
            for (0..32) |k| m[k] = if (k % 4 == 3) 0 else 0xff;
            break :blk m;
        };
        var i: usize = 0;
        while (i + 32 <= img.data.len) : (i += 32) {
            const v: V = img.data[i..][0..32].*;
            img.data[i..][0..32].* = v ^ mask;
        }
        while (i < img.data.len) : (i += 1) {
            if (i % 4 != 3) img.data[i] = 255 - img.data[i];
        }
        return;
    }
    mapColor(img, struct {
        fn f(comptime T: type, c: T, _: void) T {
            return maxValue(T) - c;
        }
    }.f, {});
}

/// Upstream `apply_contrast`: image-rs' contrast curve on the color
/// channels only, truncating after the clamp. In place.
pub fn contrast(img: *Image, amount: f32) void {
    const percent = std.math.pow(f32, (100.0 + amount) / 100.0, 2);
    switch (img.color.sampleBytes()) {
        1 => {
            // A 256-entry table, then the same per-sample loop as below.
            var lut: [256]u8 = undefined;
            for (0..256) |c| lut[c] = contrastCurve(u8, @intCast(c), percent);
            const n = img.color.channels();
            const color_n = if (img.color.hasAlpha()) n - 1 else n;
            var i: usize = 0;
            while (i < img.data.len) : (i += n) {
                for (0..color_n) |c| img.data[i + c] = lut[img.data[i + c]];
            }
        },
        else => mapColor(img, struct {
            fn f(comptime T: type, c: T, p: f32) T {
                return contrastCurve(T, c, p);
            }
        }.f, percent),
    }
}

fn contrastCurve(comptime T: type, c: T, percent: f32) T {
    const max: f32 = toF32(maxValue(T));
    const v = std.math.clamp(((toF32(c) / max - 0.5) * percent + 0.5) * max, 0.0, max);
    return satCast(T, v);
}

/// image-rs `brighten` (alpha untouched).
pub fn brighten(img: *Image, value: i32) void {
    if (img.color.sampleBytes() == 1) {
        var lut: [256]u8 = undefined;
        for (0..256) |c| lut[c] = @intCast(std.math.clamp(@as(i64, @intCast(c)) + value, 0, 255));
        const n = img.color.channels();
        const color_n = if (img.color.hasAlpha()) n - 1 else n;
        var i: usize = 0;
        while (i < img.data.len) : (i += n) {
            for (0..color_n) |c| img.data[i + c] = lut[img.data[i + c]];
        }
        return;
    }
    mapColor(img, struct {
        fn f(comptime T: type, c: T, v: i32) T {
            if (T == f32) {
                // NumCast f32 -> i32 truncates; the max of f32 is 1.
                const ci: i64 = satCast(i32, c);
                return @floatFromInt(std.math.clamp(ci + v, 0, 1));
            }
            return @intCast(std.math.clamp(@as(i64, c) + v, 0, std.math.maxInt(T)));
        }
    }.f, value);
}

/// Upstream `apply_huerotate`: the CSS hue-rotate matrix on RGB(A), alpha
/// and grayscale untouched; 0 / 360 degrees are no-ops.
pub fn huerotate(img: *Image, degrees: i32) void {
    if (@mod(degrees, 360) == 0) return;
    const angle = @as(f64, @floatFromInt(degrees)) * (std.math.pi / 180.0);
    const cosv = libm.cos(angle);
    const sinv = libm.sin(angle);
    const m = [9]f64{
        0.213 + cosv * 0.787 - sinv * 0.213,
        0.715 - cosv * 0.715 - sinv * 0.715,
        0.072 - cosv * 0.072 + sinv * 0.928,
        0.213 - cosv * 0.213 + sinv * 0.143,
        0.715 + cosv * 0.285 + sinv * 0.140,
        0.072 - cosv * 0.072 - sinv * 0.283,
        0.213 - cosv * 0.213 - sinv * 0.787,
        0.715 - cosv * 0.715 + sinv * 0.715,
        0.072 + cosv * 0.928 + sinv * 0.072,
    };
    switch (img.color) {
        inline .Rgb8, .Rgba8, .Rgb16, .Rgba16, .Rgb32F, .Rgba32F => |ct| {
            const T = comptime ct.Sample();
            const n = comptime ct.channels();
            const s = img.samples(T);
            var i: usize = 0;
            while (i < s.len) : (i += n) {
                const r = toF64(s[i]);
                const g = toF64(s[i + 1]);
                const b = toF64(s[i + 2]);
                const out = [3]f64{ m[0] * r + m[1] * g + m[2] * b, m[3] * r + m[4] * g + m[5] * b, m[6] * r + m[7] * g + m[8] * b };
                inline for (0..3) |c| {
                    s[i + c] = if (T == f32) blk: {
                        const v: f32 = @floatCast(out[c]);
                        break :blk if (v < 0) 0 else v;
                    } else satCast(T, clampF(out[c], 0, toF64(maxValue(T))));
                }
            }
        },
        else => {},
    }
}

inline fn toF64(v: anytype) f64 {
    return switch (@TypeOf(v)) {
        f32 => v,
        else => @floatFromInt(v),
    };
}

/// Upstream `apply_opacity`: RGBA of the same depth, alpha times `factor`
/// (clamped to [0, 1]; a non-finite factor is 1).
pub fn opacity(src: Image, factor_: f32) Error!Image {
    const factor: f32 = if (std.math.isFinite(factor_)) std.math.clamp(factor_, 0, 1) else 1;
    switch (src.color.sampleBytes()) {
        2 => {
            var out = try image.convert(src, .Rgba16);
            const s = out.samples(u16);
            var i: usize = 3;
            while (i < s.len) : (i += 4) s[i] = roundCast(u16, std.math.clamp(@round(toF32(s[i]) * factor), 0, 65535));
            return out;
        },
        4 => {
            var out = try image.convert(src, .Rgba32F);
            const s = out.samples(f32);
            var i: usize = 3;
            while (i < s.len) : (i += 4) {
                const a = s[i];
                const normalized: f32 = if (std.math.isNan(a)) 0 else std.math.clamp(a, 0, 1);
                s[i] = normalized * factor;
            }
            return out;
        },
        else => {
            var out = try image.convert(src, .Rgba8);
            var lut: [256]u8 = undefined;
            for (0..256) |a| lut[a] = roundCast(u8, std.math.clamp(@round(@as(f32, @floatFromInt(a)) * factor), 0, 255));
            var i: usize = 3;
            while (i < out.data.len) : (i += 4) out.data[i] = lut[out.data[i]];
            return out;
        },
    }
}

// --- filters ------------------------------------------------------------------

/// image-rs `GaussianBlurParameters::kernel_size_from_sigma`.
fn kernelSize(sigma: f32) usize {
    const possible: u32 = satCast(u32, @max((((sigma - 0.8) / 0.3) + 1.0) * 2.0 + 1.0, 3.0));
    return if (possible % 2 == 0) possible + 1 else possible;
}

/// image-rs `get_gaussian_kernel_1d`.
fn gaussianKernel(gpa: std.mem.Allocator, width: usize, sigma: f32) ![]f32 {
    const k = try gpa.alloc(f32, width);
    var sum: f32 = 0;
    const scale = 1.0 / (@sqrt(2.0 * std.math.pi) * sigma);
    const mean: f32 = @floatFromInt(width / 2);
    for (k, 0..) |*w, x| {
        const d = (@as(f32, @floatFromInt(x)) - mean) / sigma;
        w.* = libm.expf(-0.5 * (d * d)) * scale;
        sum += w.*;
    }
    if (sum != 0) {
        const s = 1.0 / sum;
        for (k) |*w| w.* *= s;
    }
    return k;
}

/// image-rs `DynamicImage::blur` (sigma 0 means 0.8): separable Gaussian
/// with clamped edges, in Q15 fixed point for 8/16-bit images (rounded to
/// the sample type after each pass) and f32 otherwise.
pub fn blur(gpa: std.mem.Allocator, src: Image, sigma_: f32) !Image {
    const sigma = if (sigma_ == 0) 0.8 else sigma_;
    return blurWith(gpa, src, sigma, false);
}

/// The f32 Gaussian of image-rs `blur_advanced` (used by `unsharpen`):
/// samples are converted to f32, filtered, then rounded back once.
fn blurFloat(gpa: std.mem.Allocator, src: Image, sigma: f32) !Image {
    return blurWith(gpa, src, sigma, true);
}

fn blurWith(gpa: std.mem.Allocator, src: Image, sigma: f32, float: bool) !Image {
    if (!std.math.isNormal(sigma) or sigma < 0) return error.InvalidSigma;
    const kernel = try gaussianKernel(gpa, kernelSize(sigma), sigma);
    defer gpa.free(kernel);
    var out = try Image.init(src.width, src.height, src.color);
    errdefer out.deinit();
    if (src.width == 0 or src.height == 0) return out;
    var args: BlurArgs = .{ .src = src.data.ptr, .dst = out.data.ptr, .width = src.width, .height = src.height, .color = @intFromEnum(src.color), .in_f32 = float, .kernel = kernel.ptr, .kernel_len = kernel.len };
    simd.get().blur(&args);
    if (!args.ok) return error.OutOfMemory;
    return out;
}

/// The arguments of the dispatched blur (`simd.Kernels.blur`): `dst` has
/// the size of `src`; `in_f32` selects `blurFloat`'s arithmetic.
pub const BlurArgs = extern struct {
    src: [*]const u8,
    dst: [*]u8,
    width: u32,
    height: u32,
    color: u8,
    in_f32: bool,
    kernel: [*]const f32,
    kernel_len: usize,
    ok: bool = false,
};

/// Both blurs (`simd.Kernels.blur`). The f32 paths multiply-add as
/// upstream's binary for the architecture does: fused on AArch64 (see
/// `fused`), a multiply then an add elsewhere, at every level.
pub fn blurC(a: *BlurArgs) callconv(.c) void {
    blurRun(a) catch return;
    a.ok = true;
}

fn blurRun(a: *const BlurArgs) !void {
    const gpa = image.allocator;
    const color: ColorType = @enumFromInt(a.color);
    const kernel = a.kernel[0..a.kernel_len];
    const width = a.width;
    const height = a.height;
    const n_samples = @as(usize, width) * height * color.channels();
    switch (color) {
        inline else => |ct| {
            const T = comptime ct.Sample();
            const n = comptime ct.channels();
            const src: []const T = @as([*]const T, @ptrCast(@alignCast(a.src)))[0..n_samples];
            const dst: []T = @as([*]T, @ptrCast(@alignCast(a.dst)))[0..n_samples];
            if (a.in_f32) {
                const fa = try gpa.alloc(f32, n_samples);
                defer gpa.free(fa);
                const fb = try gpa.alloc(f32, n_samples);
                defer gpa.free(fb);
                samplesToF32(T, src, fa);
                separable(f32, f32, n, fa, fb, width, height, kernel, .row);
                separable(f32, f32, n, fb, fa, width, height, kernel, .column);
                f32ToSamples(T, fa, dst);
            } else {
                const tmp = try gpa.alloc(T, n_samples);
                defer gpa.free(tmp);
                if (T == f32) {
                    separable(f32, f32, n, src, tmp, width, height, kernel, .row);
                    separable(f32, f32, n, tmp, dst, width, height, kernel, .column);
                } else {
                    const q = try gpa.alloc(u32, kernel.len);
                    defer gpa.free(q);
                    // Rust `as u32` of the scaled weight, capped below 1.0.
                    for (kernel, q) |k, *d| d.* = satCast(u32, @max(@min(k * 32768.0, 32767.0), 0.0));
                    separable(T, u32, n, src, tmp, width, height, q, .row);
                    separable(T, u32, n, tmp, dst, width, height, q, .column);
                }
            }
        },
    }
}

/// `d[i] = toF32(s[i])`, a vector at a time.
fn samplesToF32(comptime T: type, s: []const T, d: []f32) void {
    const L = 16;
    var i: usize = 0;
    if (T != f32) while (i + L <= s.len) : (i += L) {
        d[i..][0..L].* = simd.toF32(L, T, s[i..][0..L].*);
    };
    for (s[i..], d[i..]) |v, *o| o.* = toF32(v);
}

/// `d[i] = roundCast(T, s[i])`, a vector at a time: the same rounding
/// (halves away from zero), saturation and NaN to 0.
fn f32ToSamples(comptime T: type, s: []const f32, d: []T) void {
    const L = 16;
    const V = @Vector(L, f32);
    var i: usize = 0;
    if (T != f32) while (i + L <= s.len) : (i += L) {
        const v: V = s[i..][0..L].*;
        const t = @trunc(v);
        const f = v - t;
        const one: V = @splat(1);
        const zero: V = @splat(0);
        var r = t + @select(f32, f >= @as(V, @splat(0.5)), one, zero) - @select(f32, f <= @as(V, @splat(-0.5)), one, zero);
        r = @select(f32, r == r, r, zero);
        r = @min(@max(r, zero), @as(V, @splat(@floatFromInt(std.math.maxInt(T)))));
        d[i..][0..L].* = @as(@Vector(L, T), @intFromFloat(r));
    };
    for (s[i..], d[i..]) |v, *o| o.* = roundCast(T, v);
}

const Pass = enum { row, column };

/// One pass of a symmetric separable filter (image-rs `filter_1d`):
/// centre tap first, then pairs from the outside in, `K * (a + b)`.
fn separable(comptime T: type, comptime K: type, comptime n: usize, src: []const T, dst: []T, width: u32, height: u32, kernel: []const K, pass: Pass) void {
    const half = kernel.len / 2;
    const hc = kernel[half];
    const w: usize = width;
    const h: usize = height;
    const A = if (K == u32) u32 else f32;
    // Four registers of accumulators per step.
    const L = simd.vector_bytes;
    const V = @Vector(L, A);
    switch (pass) {
        .row => for (0..h) |y| {
            const row = src[y * w * n ..][0 .. w * n];
            const out = dst[y * w * n ..][0 .. w * n];
            // The pixels whose taps are all inside the row: as flat
            // samples, tap `i` of sample `s` is `s +- (half - i) * n`.
            const lo = @min(half, w);
            const hi = if (w > 2 * half) w - half else lo;
            for (0..lo) |x| inline for (0..n) |c| {
                out[x * n + c] = rowSample(T, K, A, n, row, w, x, c, kernel);
            };
            var s = lo * n;
            while (s + L <= hi * n) : (s += L) {
                var acc: V = loadV(A, L, T, row[s..][0..L]) * @as(V, @splat(hc));
                for (0..half) |i| {
                    const d = (half - i) * n;
                    acc = tap(T, A, L, acc, row[s - d ..][0..L], row[s + d ..][0..L], kernel[i]);
                }
                storeV(T, A, L, out[s..][0..L], acc);
            }
            while (s < w * n) : (s += 1) out[s] = rowSample(T, K, A, n, row, w, s / n, s % n, kernel);
        },
        .column => {
            // Whole rows at a time: vectors across the row.
            const stride = w * n;
            for (0..h) |y| {
                const out = dst[y * stride ..][0..stride];
                const center = src[y * stride ..][0..stride];
                var x: usize = 0;
                while (x + L <= stride) : (x += L) {
                    var acc: V = loadV(A, L, T, center[x..][0..L]) * @as(V, @splat(hc));
                    for (0..half) |i| {
                        const ya = clampIndex(@as(isize, @intCast(y)) + @as(isize, @intCast(i)) - @as(isize, @intCast(half)), h);
                        const yb = clampIndex(@as(isize, @intCast(y)) + @as(isize, @intCast(half)) - @as(isize, @intCast(i)), h);
                        acc = tap(T, A, L, acc, src[ya * stride + x ..][0..L], src[yb * stride + x ..][0..L], kernel[i]);
                    }
                    storeV(T, A, L, out[x..][0..L], acc);
                }
                while (x < stride) : (x += 1) {
                    var acc: A = widen(A, center[x]) * hc;
                    for (0..half) |i| {
                        const ya = clampIndex(@as(isize, @intCast(y)) + @as(isize, @intCast(i)) - @as(isize, @intCast(half)), h);
                        const yb = clampIndex(@as(isize, @intCast(y)) + @as(isize, @intCast(half)) - @as(isize, @intCast(i)), h);
                        acc = mulAcc(A, acc, widen(A, src[ya * stride + x]) + widen(A, src[yb * stride + x]), kernel[i]);
                    }
                    out[x] = store(T, A, acc);
                }
            }
        },
    }
}

/// One output sample of the row pass, with clamped edges.
inline fn rowSample(comptime T: type, comptime K: type, comptime A: type, comptime n: usize, row: []const T, w: usize, x: usize, c: usize, kernel: []const K) T {
    const half = kernel.len / 2;
    var acc: A = widen(A, row[x * n + c]) * kernel[half];
    for (0..half) |i| {
        const xa = clampIndex(@as(isize, @intCast(x)) + @as(isize, @intCast(i)) - @as(isize, @intCast(half)), w);
        const xb = clampIndex(@as(isize, @intCast(x)) + @as(isize, @intCast(half)) - @as(isize, @intCast(i)), w);
        acc = mulAcc(A, acc, widen(A, row[xa * n + c]) + widen(A, row[xb * n + c]), kernel[i]);
    }
    return store(T, A, acc);
}

/// One pair of taps: `acc + k * (a + b)`.
inline fn tap(comptime T: type, comptime A: type, comptime L: usize, acc: @Vector(L, A), a: *const [L]T, b: *const [L]T, k: A) @Vector(L, A) {
    const V = @Vector(L, A);
    if (T == u8 and A == u32) {
        // The sum of two u8 and the Q15 weight fit u16: a widening u16
        // multiply (one instruction per four lanes on WebAssembly).
        const x: @Vector(L, u16) = @as(@Vector(L, u8), a.*);
        const y: @Vector(L, u16) = @as(@Vector(L, u8), b.*);
        const k16: @Vector(L, u16) = @splat(@intCast(k));
        return acc + @as(V, x + y) * @as(V, k16);
    }
    const sum = loadV(A, L, T, a) + loadV(A, L, T, b);
    return if (A == f32 and fused) @mulAdd(V, sum, @as(V, @splat(k)), acc) else acc + sum * @as(V, @splat(k));
}

inline fn loadV(comptime A: type, comptime L: usize, comptime T: type, s: *const [L]T) @Vector(L, A) {
    const v: @Vector(L, T) = s.*;
    return if (A == T) v else if (A == f32) @floatFromInt(v) else @intCast(v);
}

inline fn widen(comptime A: type, v: anytype) A {
    if (A == f32) return toF32(v);
    return @intCast(v);
}

inline fn mulAcc(comptime A: type, acc: A, s: A, k: A) A {
    if (A == f32 and fused) return @mulAdd(f32, s, k, acc);
    return acc + s * k;
}

/// Whether the f32 blur fuses its multiply-adds, as upstream's does where
/// image-rs (`multiply_accumulate`) knows at compile time that the CPU has
/// FMA: on AArch64, and not in upstream's x86-64 (baseline) and wasm32
/// binaries.
const fused = @import("builtin").cpu.arch == .aarch64;

/// `store` of a vector of accumulators (whole vectors where the
/// arithmetic is integer, or f32 kept as is).
inline fn storeV(comptime T: type, comptime A: type, comptime L: usize, out: *[L]T, acc: @Vector(L, A)) void {
    if (A == f32 and T != f32) {
        inline for (0..L) |k| out[k] = store(T, A, acc[k]);
    } else if (A == f32) {
        out.* = acc;
    } else {
        const max: @Vector(L, A) = @splat(std.math.maxInt(T));
        const v: @Vector(L, T) = @intCast(@min((acc + @as(@Vector(L, A), @splat(1 << 14))) >> @splat(15), max));
        out.* = v;
    }
}

inline fn store(comptime T: type, comptime A: type, v: A) T {
    if (A == f32) return if (T == f32) v else roundCast(T, v);
    // Q15 back to the sample type (image-rs `ToStorage`).
    return @intCast(@min((v + (1 << 14)) >> 15, std.math.maxInt(T)));
}

inline fn clampIndex(i: isize, n: usize) usize {
    if (i < 0) return 0;
    const u: usize = @intCast(i);
    return @min(u, n - 1);
}

/// image-rs `unsharpen`: f32 blur, then `c + (c - blurred)` where the
/// difference exceeds `threshold` (compared as integers).
pub fn unsharpen(gpa: std.mem.Allocator, src: Image, sigma: f32, threshold: i32) !Image {
    var out = try blurFloat(gpa, src, sigma);
    errdefer out.deinit();
    switch (src.color) {
        inline else => |ct| {
            const T = comptime ct.Sample();
            const max: i64 = if (T == f32) 1 else std.math.maxInt(T);
            const a = src.samples(T);
            const b = out.samples(T);
            var start: usize = 0;
            if (T != f32) {
                // The same in i32 lanes (the samples and their differences fit).
                const L = 16;
                const I = @Vector(L, i32);
                const thr: I = @splat(threshold);
                while (start + L <= a.len) : (start += L) {
                    const ic: I = @as(@Vector(L, T), a[start..][0..L].*);
                    const id: I = @as(@Vector(L, T), b[start..][0..L].*);
                    const diff = ic - id;
                    const sharp = std.math.clamp(ic + diff, @as(I, @splat(0)), @as(I, @splat(@intCast(max))));
                    const r = @select(i32, @as(I, @intCast(@abs(diff))) > thr, sharp, ic);
                    b[start..][0..L].* = @as(@Vector(L, T), @intCast(r));
                }
            }
            for (a[start..], b[start..]) |c, *d| {
                const ic: i64 = if (T == f32) satCast(i32, c) else c;
                const id: i64 = if (T == f32) satCast(i32, d.*) else d.*;
                const diff = ic - id;
                d.* = if (@abs(diff) > threshold) (if (T == f32) @floatFromInt(std.math.clamp(ic + diff, 0, max)) else @intCast(std.math.clamp(ic + diff, 0, max))) else c;
            }
        },
    }
    return out;
}

/// image-rs `filter3x3`: interior pixels only (the 1-pixel border stays
/// zero, alpha included), every channel, kernel normalised by its sum.
pub fn filter3x3(src: Image, kernel: [9]f32) Error!Image {
    var out = try Image.initZeroed(src.width, src.height, src.color);
    if (src.width < 3 or src.height < 3) return out;
    var sum: f32 = 0;
    for (kernel) |k| sum += k;
    const inv: f32 = if (sum == 0) 1 else 1 / sum;
    switch (src.color) {
        inline else => |ct| {
            const T = comptime ct.Sample();
            const n = comptime ct.channels();
            const s = src.samples(T);
            const d = out.samples(T);
            const w: usize = src.width;
            const max = toF32(maxValue(T));
            for (1..src.height - 1) |y| {
                for (1..w - 1) |x| {
                    var t: [n]f32 = @splat(0);
                    inline for (0..9) |k| {
                        const xx = x + k % 3 - 1;
                        const yy = y + k / 3 - 1;
                        const p = s[(yy * w + xx) * n ..][0..n];
                        inline for (0..n) |c| t[c] += toF32(p[c]) * kernel[k];
                    }
                    inline for (0..n) |c| d[(y * w + x) * n + c] = satCast(T, std.math.clamp(t[c] * inv, 0, max));
                }
            }
        },
    }
    return out;
}

// --- overlay / composite --------------------------------------------------------

pub const BlendMode = enum(u8) { Over, Clear, Source, In, Out, Atop, Dest, DestOver, DestIn, DestOut, DestAtop, Xor, Add, Saturate, Multiply, Screen, Overlay, Darken, Lighten, ColorDodge, ColorBurn, HardLight, SoftLight, Difference, Exclusion };

pub const Gravity = enum(u8) { Center, North, NorthEast, East, SouthEast, South, SouthWest, West, NorthWest };

/// Upstream `resolve_position`.
pub fn resolvePosition(has_offset: bool, left: i64, top: i64, gravity: Gravity, bw: u32, bh: u32, tw: u32, th: u32) [2]i64 {
    if (has_offset) return .{ left, top };
    const bw_: i64 = bw;
    const bh_: i64 = bh;
    const tw_: i64 = tw;
    const th_: i64 = th;
    const cx = @divTrunc(bw_ - tw_, 2);
    const cy = @divTrunc(bh_ - th_, 2);
    const right = bw_ - tw_;
    const bottom = bh_ - th_;
    return switch (gravity) {
        .NorthWest => .{ 0, 0 },
        .North => .{ cx, 0 },
        .NorthEast => .{ right, 0 },
        .West => .{ 0, cy },
        .Center => .{ cx, cy },
        .East => .{ right, cy },
        .SouthWest => .{ 0, bottom },
        .South => .{ cx, bottom },
        .SouthEast => .{ right, bottom },
    };
}

const Bounds = struct { bx: u32, by: u32, tx: u32, ty: u32, w: u32, h: u32 };

/// image-rs `overlay_bounds_ext` / upstream `overlap_bounds`.
fn overlapBounds(bw: u32, bh: u32, tw: u32, th: u32, x: i64, y: i64) Bounds {
    if (x > bw or y > bh or x +| @as(i64, tw) <= 0 or y +| @as(i64, th) <= 0) return .{ .bx = 0, .by = 0, .tx = 0, .ty = 0, .w = 0, .h = 0 };
    const max_x: u32 = @intCast(std.math.clamp(x +| @as(i64, tw), 0, bw));
    const max_y: u32 = @intCast(std.math.clamp(y +| @as(i64, th), 0, bh));
    const bx: u32 = @intCast(std.math.clamp(x, 0, bw));
    const by: u32 = @intCast(std.math.clamp(y, 0, bh));
    return .{
        .bx = bx,
        .by = by,
        .tx = @intCast(std.math.clamp(-%x, 0, tw)),
        .ty = @intCast(std.math.clamp(-%y, 0, th)),
        .w = max_x - bx,
        .h = max_y - by,
    };
}

/// Legacy `overlay()`: image-rs `imageops::overlay` on `DynamicImage`s,
/// i.e. every pixel through `Rgba<u8>` (`get_pixel`), blended with
/// `Rgba::blend` (float source-over, truncated) and put back in the base's
/// color type. In place.
pub fn overlay(base: *Image, top: Image, x: i64, y: i64) Error!void {
    const b = overlapBounds(base.width, base.height, top.width, top.height, x, y);
    if (b.w == 0 or b.h == 0) return;
    // The top as RGBA8 (only the overlapping part is read).
    var top8 = if (top.color == .Rgba8) top else try image.convert(top, .Rgba8);
    defer if (top.color != .Rgba8) top8.deinit();
    switch (base.color) {
        inline else => |ct| {
            for (0..b.h) |j| {
                for (0..b.w) |i| {
                    const tp = top8.data[((b.ty + j) * top.width + b.tx + i) * 4 ..][0..4];
                    const px = (b.by + j) * @as(usize, base.width) + b.bx + i;
                    var bg = getRgba8(ct, base.*, px);
                    blendRgba8(&bg, tp.*);
                    putRgba8(ct, base, px, bg);
                }
            }
        },
    }
}

fn getRgba8(comptime ct: ColorType, img: Image, px: usize) [4]u8 {
    const T = comptime ct.Sample();
    const n = comptime ct.channels();
    const p = img.samples(T)[px * n ..][0..n];
    var out: [4]u8 = undefined;
    if (comptime ct.isGray()) {
        const l = to8(T, p[0]);
        out = .{ l, l, l, 255 };
    } else {
        out = .{ to8(T, p[0]), to8(T, p[1]), to8(T, p[2]), 255 };
    }
    if (comptime ct.hasAlpha()) out[3] = to8(T, p[n - 1]);
    return out;
}

fn putRgba8(comptime ct: ColorType, img: *Image, px: usize, v: [4]u8) void {
    const T = comptime ct.Sample();
    const n = comptime ct.channels();
    const p = img.samples(T)[px * n ..][0..n];
    if (comptime ct.isGray()) {
        p[0] = from8(T, image.luma(u8, v[0], v[1], v[2]));
    } else {
        inline for (0..3) |c| p[c] = from8(T, v[c]);
    }
    if (comptime ct.hasAlpha()) p[n - 1] = from8(T, v[3]);
}

inline fn to8(comptime T: type, v: T) u8 {
    return switch (T) {
        u8 => v,
        u16 => image.u16ToU8(v),
        else => image.f32ToU8(v),
    };
}

inline fn from8(comptime T: type, v: u8) T {
    return switch (T) {
        u8 => v,
        u16 => image.u8ToU16(v),
        else => @as(f32, @floatFromInt(v)) / 255.0,
    };
}

/// image-rs `Rgba::<u8>::blend`.
fn blendRgba8(bg: *[4]u8, fg: [4]u8) void {
    if (fg[3] == 0) return;
    if (fg[3] == 255) {
        bg.* = fg;
        return;
    }
    const bg_a = @as(f32, @floatFromInt(bg[3])) / 255.0;
    const fg_a = @as(f32, @floatFromInt(fg[3])) / 255.0;
    const alpha_final = bg_a + fg_a - bg_a * fg_a;
    if (alpha_final == 0) return;
    var out: [4]u8 = undefined;
    inline for (0..3) |c| {
        const bgc = @as(f32, @floatFromInt(bg[c])) / 255.0;
        const fgc = @as(f32, @floatFromInt(fg[c])) / 255.0;
        const v = (fgc * fg_a + bgc * bg_a * (1.0 - fg_a)) / alpha_final;
        out[c] = satCast(u8, 255.0 * v);
    }
    out[3] = satCast(u8, 255.0 * alpha_final);
    bg.* = out;
}

fn colorDodge(cb: f32, cs: f32) f32 {
    if (cb == 0) return 0;
    if (cs == 1) return 1;
    return @min(cb / (1 - cs), 1);
}
fn colorBurn(cb: f32, cs: f32) f32 {
    if (cb == 1) return 1;
    if (cs == 0) return 0;
    return 1 - @min((1 - cb) / cs, 1);
}
fn hardLight(cb: f32, cs: f32) f32 {
    if (cs <= 0.5) return 2 * cb * cs;
    const d = 2 * cs - 1;
    return cb + d - cb * d;
}
fn softLight(cb: f32, cs: f32) f32 {
    const d = if (cb <= 0.25) ((16 * cb - 12) * cb + 4) * cb else @sqrt(cb);
    if (cs <= 0.5) return cb - (1 - 2 * cs) * cb * (1 - cb);
    return cb + (2 * cs - 1) * (d - cb);
}

fn separableBlend(mode: BlendMode, cb: f32, cs: f32) ?f32 {
    return switch (mode) {
        .Multiply => cb * cs,
        .Screen => cb + cs - cb * cs,
        .Overlay => hardLight(cs, cb),
        .Darken => @min(cb, cs),
        .Lighten => @max(cb, cs),
        .ColorDodge => colorDodge(cb, cs),
        .ColorBurn => colorBurn(cb, cs),
        .HardLight => hardLight(cb, cs),
        .SoftLight => softLight(cb, cs),
        .Difference => @abs(cb - cs),
        .Exclusion => cb + cs - 2 * cb * cs,
        else => null,
    };
}

fn pdCoeffs(mode: BlendMode, a_s: f32, ab: f32) [2]f32 {
    return switch (mode) {
        .Clear => .{ 0, 0 },
        .Source => .{ 1, 0 },
        .Dest => .{ 0, 1 },
        .DestOver => .{ 1 - ab, 1 },
        .In => .{ ab, 0 },
        .DestIn => .{ 0, a_s },
        .Out => .{ 1 - ab, 0 },
        .DestOut => .{ 0, 1 - a_s },
        .Atop => .{ ab, 1 - a_s },
        .DestAtop => .{ 1 - ab, a_s },
        .Xor => .{ 1 - ab, 1 - a_s },
        .Add => .{ 1, 1 },
        .Saturate => .{ if (a_s > 0) @min(1 - ab, a_s) / a_s else 0, 1 },
        else => .{ 1, 1 - a_s },
    };
}

fn blendRgbaF32(cb: [4]f32, cs: [4]f32, mode: BlendMode, op: f32) [4]f32 {
    const ab = cb[3];
    const a_s = std.math.clamp(cs[3] * op, 0, 1);
    const f = pdCoeffs(mode, a_s, ab);
    const ao = std.math.clamp(a_s * f[0] + ab * f[1], 0, 1);
    var out: [4]f32 = undefined;
    inline for (0..3) |c| {
        const b = separableBlend(mode, cb[c], cs[c]) orelse cs[c];
        const cs_blended = (1 - ab) * cs[c] + ab * b;
        const co = a_s * f[0] * cs_blended + ab * f[1] * cb[c];
        out[c] = if (ao > 0) std.math.clamp(co / ao, 0, 1) else 0;
    }
    out[3] = ao;
    return out;
}

fn clearsDest(mode: BlendMode) bool {
    return switch (mode) {
        .Clear, .Source, .In, .Out, .DestIn, .DestAtop => true,
        else => false,
    };
}

inline fn normF32(v: f32) f32 {
    return if (std.math.isNan(v)) 0 else std.math.clamp(v, 0, 1);
}

/// One `composite()` item onto an RGBA working image (`base` is RGBA8,
/// RGBA16 or RGBA32F; `top` has the same color type). Upstream
/// `composite_into_{u8,u16,f32}`.
pub fn compositeInto(base: *Image, top: Image, x: i64, y: i64, mode: BlendMode, op: f32, tile: bool) void {
    std.debug.assert(base.color == top.color);
    switch (base.color) {
        inline .Rgba8, .Rgba16, .Rgba32F => |ct| compositeTyped(ct.Sample(), base, top, x, y, mode, op, tile),
        else => unreachable,
    }
}

fn compositeTyped(comptime T: type, base: *Image, top: Image, x: i64, y: i64, mode: BlendMode, op: f32, tile: bool) void {
    const bw = base.width;
    const bh = base.height;
    const tw = top.width;
    const th = top.height;
    if (tw == 0 or th == 0) return;
    const bs = base.samples(T);
    const ts = top.samples(T);
    const max = toF32(maxValue(T));

    var placements: Placements = .init(tile, bw, bh, tw, th, x, y);
    while (placements.next()) |pos| {
        const b = overlapBounds(bw, bh, tw, th, pos[0], pos[1]);
        for (0..b.h) |ry| {
            for (0..b.w) |rx| {
                const s = ts[((b.ty + ry) * @as(usize, tw) + b.tx + rx) * 4 ..][0..4];
                const d = bs[((b.by + ry) * @as(usize, bw) + b.bx + rx) * 4 ..][0..4];
                var cs: [4]f32 = undefined;
                var cb: [4]f32 = undefined;
                const a_s = std.math.clamp((if (T == f32) normF32(s[3]) else toF32(s[3]) / max) * op, 0, 1);
                const dst_a = if (T == f32) d[3] else toF32(d[3]) / max;
                const preserves = mode == .Dest or (a_s == 0 and !clearsDest(mode)) or (mode == .DestOver and dst_a >= 1);
                if (preserves) continue;
                inline for (0..4) |c| {
                    cs[c] = if (T == f32) normF32(s[c]) else toF32(s[c]) / max;
                    cb[c] = if (T == f32) normF32(d[c]) else toF32(d[c]) / max;
                }
                const out = blendRgbaF32(cb, cs, mode, op);
                inline for (0..4) |c| d[c] = if (T == f32) out[c] else satCast(T, std.math.clamp(@round(out[c] * max), 0, max));
            }
        }
    }
    if (!tile and clearsDest(mode)) {
        const b = overlapBounds(bw, bh, tw, th, x, y);
        for (0..bh) |py| {
            const inside_y = py >= b.by and py < b.by + b.h;
            for (0..bw) |px| {
                if (inside_y and px >= b.bx and px < b.bx + b.w) continue;
                @memset(bs[(py * @as(usize, bw) + px) * 4 ..][0..4], 0);
            }
        }
    }
}

/// Upstream `for_each_placement`: one placement, or a grid phased so a tile
/// lands on (x, y).
const Placements = struct {
    tile: bool,
    bw: i64,
    bh: i64,
    tw: i64,
    th: i64,
    start_x: i64,
    ox: i64,
    oy: i64,
    done: bool = false,

    fn init(tile: bool, bw: u32, bh: u32, tw: u32, th: u32, x: i64, y: i64) Placements {
        const tw_: i64 = tw;
        const th_: i64 = th;
        if (!tile) return .{ .tile = false, .bw = bw, .bh = bh, .tw = tw_, .th = th_, .start_x = x, .ox = x, .oy = y };
        const sx = @mod(x, tw_) - tw_;
        const sy = @mod(y, th_) - th_;
        return .{ .tile = true, .bw = bw, .bh = bh, .tw = tw_, .th = th_, .start_x = sx, .ox = sx, .oy = sy };
    }

    fn next(p: *Placements) ?[2]i64 {
        if (p.done) return null;
        if (!p.tile) {
            p.done = true;
            return .{ p.ox, p.oy };
        }
        if (p.oy >= p.bh) return null;
        const pos: [2]i64 = .{ p.ox, p.oy };
        p.ox += p.tw;
        if (p.ox >= p.bw) {
            p.ox = p.start_x;
            p.oy += p.th;
        }
        return pos;
    }
};

/// The RGBA working type of a composite on a base of `ct`.
pub fn workingColor(ct: ColorType) ColorType {
    return switch (ct.sampleBytes()) {
        1 => .Rgba8,
        2 => .Rgba16,
        else => .Rgba32F,
    };
}

/// Upstream `finalize_composite`: flatten onto black when the original had
/// no alpha, then convert back to the original color type.
pub fn finalizeComposite(img: *Image, original: ColorType) Error!void {
    if (!original.hasAlpha()) {
        switch (img.color) {
            inline .Rgba8, .Rgba16 => |ct| {
                const T = comptime ct.Sample();
                const max = toF32(maxValue(T));
                const s = img.samples(T);
                var i: usize = 0;
                while (i < s.len) : (i += 4) {
                    const a = toF32(s[i + 3]) / max;
                    inline for (0..3) |c| s[i + c] = satCast(T, std.math.clamp(@round(toF32(s[i + c]) * a), 0, max));
                    s[i + 3] = maxValue(T);
                }
            },
            .Rgba32F => {
                const s = img.samples(f32);
                var i: usize = 0;
                while (i < s.len) : (i += 4) {
                    const a = s[i + 3];
                    inline for (0..3) |c| s[i + c] *= a;
                    s[i + 3] = 1;
                }
            },
            else => {},
        }
    }
    if (img.color != original) {
        const out = try image.convert(img.*, original);
        img.replace(out);
    }
}

test "rotate / flip round trips" {
    var img = try Image.init(3, 2, .Rgb8);
    defer img.deinit();
    for (img.data, 0..) |*b, i| b.* = @intCast(i);
    var r90 = try transform(img, .rotate90);
    defer r90.deinit();
    try std.testing.expectEqual(@as(u32, 2), r90.width);
    var r270 = try transform(r90, .rotate270);
    defer r270.deinit();
    try std.testing.expectEqualSlices(u8, img.data, r270.data);
    // rotate90 puts the bottom-left pixel at the top-left.
    try std.testing.expectEqualSlices(u8, img.data[9..12], r90.data[0..3]);
}

test "crop clamps" {
    var img = try Image.initZeroed(10, 10, .L8);
    defer img.deinit();
    var c = try crop(img, 8, 9, 5, 5);
    defer c.deinit();
    try std.testing.expectEqual(@as(u32, 2), c.width);
    try std.testing.expectEqual(@as(u32, 1), c.height);
}

test "blur: every CPU level, and the vector row pass, match the scalar filter" {
    var buf: [3]*const simd.Kernels = undefined;
    const tables = simd.available(&buf);
    var prng: std.Random.DefaultPrng = .init(3);
    const rnd = prng.random();
    const gpa = std.testing.allocator;
    inline for (.{ ColorType.Rgba8, ColorType.Rgb8, ColorType.La16, ColorType.Rgba32F }) |ct| {
        for ([_][2]u32{ .{ 53, 9 }, .{ 7, 31 }, .{ 2, 2 } }) |d| {
            var img = try Image.init(d[0], d[1], ct);
            defer img.deinit();
            if (ct.sampleBytes() == 4) {
                for (img.samples(f32)) |*v| v.* = rnd.float(f32);
            } else rnd.bytes(img.data);
            for ([_]f32{ 0.5, 2.0, 7.0 }) |sigma| for ([_]bool{ false, true }) |float| {
                const kernel = try gaussianKernel(gpa, kernelSize(sigma), sigma);
                defer gpa.free(kernel);
                const n = comptime ct.channels();
                const T = comptime ct.Sample();
                // The row pass, one sample at a time.
                if (!float and T != f32) {
                    const q = try gpa.alloc(u32, kernel.len);
                    defer gpa.free(q);
                    for (kernel, q) |k, *o| o.* = satCast(u32, @max(@min(k * 32768.0, 32767.0), 0.0));
                    const src = img.samples(T);
                    const out = try gpa.alloc(T, src.len);
                    defer gpa.free(out);
                    separable(T, u32, n, src, out, d[0], d[1], q, .row);
                    for (0..d[1]) |y| for (0..d[0]) |x| for (0..n) |c| {
                        try std.testing.expectEqual(rowSample(T, u32, u32, n, src[y * d[0] * n ..][0 .. d[0] * n], d[0], x, c, q), out[(y * d[0] + x) * n + c]);
                    };
                }
                var ref = try Image.init(d[0], d[1], ct);
                defer ref.deinit();
                var args: BlurArgs = .{ .src = img.data.ptr, .dst = ref.data.ptr, .width = d[0], .height = d[1], .color = @intFromEnum(ct), .in_f32 = float, .kernel = kernel.ptr, .kernel_len = kernel.len };
                tables[0].blur(&args);
                try std.testing.expect(args.ok);
                for (tables[1..]) |t| {
                    var out = try Image.init(d[0], d[1], ct);
                    defer out.deinit();
                    args.dst = out.data.ptr;
                    args.ok = false;
                    t.blur(&args);
                    try std.testing.expect(args.ok);
                    try std.testing.expectEqualSlices(u8, ref.data, out.data);
                }
            };
        }
    }
}
