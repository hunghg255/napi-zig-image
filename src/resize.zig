//! Two resamplers, matching what upstream links:
//!
//! - `resize`: image-rs 0.25 `imageops::resize` (f32 separable filter,
//!   vertical pass first into an f32 buffer, then horizontal with
//!   clamp-and-round), with `DynamicImage::resize` / `resize_exact` /
//!   `resize_to_fill` on top.
//! - `fastResize`: fast_image_resize 5 convolution on RGBA8 (Pillow-SIMD's
//!   fixed-point scheme: f64 weights quantised to i16, i32 accumulators,
//!   vertical pass first), with `@Vector` lanes, and upstream's alpha
//!   handling around it.

const std = @import("std");
const libm = @import("libm.zig");
const image = @import("image.zig");
const ops = @import("ops.zig");
const Image = image.Image;
const Allocator = std.mem.Allocator;

/// Upstream `ResizeFilterType` (same order and values).
pub const Filter = enum(u8) { Nearest, Triangle, CatmullRom, Gaussian, Lanczos3 };

/// Upstream `ResizeFit` (shared by `resize` and `fastResize`).
pub const Fit = enum(u8) { Cover, Fill, Inside };

/// Upstream `FastResizeFilter` (same order and values).
pub const FastFilter = enum(u8) { Box, Bilinear, Hamming, CatmullRom, Mitchell, Lanczos3 };

// --- image-rs kernels (f32) ------------------------------------------------------

fn sinc32(t: f32) f32 {
    const a = t * std.math.pi;
    return if (t == 0) 1 else libm.sinf(a) / a;
}

fn kernel(filter: Filter, x: f32) f32 {
    return switch (filter) {
        .Nearest => 1,
        .Triangle => if (@abs(x) < 1) 1 - @abs(x) else 0,
        .CatmullRom => bcCubic(x, 0, 0.5),
        .Gaussian => blk: {
            const r: f32 = 0.5;
            break :blk (1.0 / (@sqrt(2.0 * std.math.pi) * r)) * libm.expf(-(x * x) / (2.0 * (r * r)));
        },
        .Lanczos3 => if (@abs(x) < 3) sinc32(x) * sinc32(x / 3) else 0,
    };
}

fn bcCubic(x: f32, b: f32, c: f32) f32 {
    const a = @abs(x);
    const k = if (a < 1)
        (12 - 9 * b - 6 * c) * (a * a * a) + (-18 + 12 * b + 6 * c) * (a * a) + (6 - 2 * b)
    else if (a < 2)
        (-b - 6 * c) * (a * a * a) + (6 * b + 30 * c) * (a * a) + (-12 * b - 48 * c) * a + (8 * b + 24 * c)
    else
        0;
    return k / 6;
}

fn support(filter: Filter) f32 {
    return switch (filter) {
        .Nearest => 0,
        .Triangle => 1,
        .CatmullRom => 2,
        .Gaussian, .Lanczos3 => 3,
    };
}

/// Per-output-pixel weights of one axis: `left[o]`, `count[o]` and the
/// weights at `w[offset[o]..][0..count[o]]`.
const Weights = struct {
    left: []u32,
    count: []u32,
    offset: []usize,
    w: []f32,

    fn init(gpa: Allocator, in_size: u32, out_size: u32, filter: Filter) !Weights {
        const ratio = @as(f32, @floatFromInt(in_size)) / @as(f32, @floatFromInt(out_size));
        const sratio: f32 = if (ratio < 1) 1 else ratio;
        const src_support = support(filter) * sratio;
        var self: Weights = .{
            .left = try gpa.alloc(u32, out_size),
            .count = try gpa.alloc(u32, out_size),
            .offset = try gpa.alloc(usize, out_size),
            .w = &.{},
        };
        var list: std.ArrayList(f32) = .empty;
        errdefer list.deinit(gpa);
        const in_i: i64 = in_size;
        for (0..out_size) |o| {
            const input = (@as(f32, @floatFromInt(o)) + 0.5) * ratio;
            const left: i64 = std.math.clamp(@as(i64, ops.satCast(i64, @floor(input - src_support))), 0, in_i - 1);
            const right: i64 = std.math.clamp(@as(i64, ops.satCast(i64, @ceil(input + src_support))), left + 1, in_i);
            const center = input - 0.5;
            const start = list.items.len;
            var sum: f32 = 0;
            var i = left;
            while (i < right) : (i += 1) {
                const wv = kernel(filter, (@as(f32, @floatFromInt(i)) - center) / sratio);
                try list.append(gpa, wv);
                sum += wv;
            }
            for (list.items[start..]) |*wv| wv.* /= sum;
            self.left[o] = @intCast(left);
            self.count[o] = @intCast(right - left);
            self.offset[o] = start;
        }
        self.w = try list.toOwnedSlice(gpa);
        return self;
    }

    fn deinit(self: Weights, gpa: Allocator) void {
        gpa.free(self.left);
        gpa.free(self.count);
        gpa.free(self.offset);
        gpa.free(self.w);
    }
};

/// image-rs `imageops::resize` on any color type.
pub fn resizeExact(gpa: Allocator, src: Image, nw: u32, nh: u32, filter: Filter) !Image {
    if (src.width == 0 or src.height == 0) return Image.initZeroed(nw, nh, src.color);
    if (nw == src.width and nh == src.height) return src.clone();
    if (nw == 0 or nh == 0) return Image.initZeroed(nw, nh, src.color);
    var out = try Image.init(nw, nh, src.color);
    errdefer out.deinit();
    switch (src.color) {
        inline else => |ct| try resizeTyped(ct.Sample(), ct.channels(), gpa, src, &out, filter),
    }
    return out;
}

fn resizeTyped(comptime T: type, comptime n: usize, gpa: Allocator, src: Image, out: *Image, filter: Filter) !void {
    const w: usize = src.width;
    const nh: usize = out.height;
    const nw: usize = out.width;
    const stride = w * n;

    // Vertical: f32 rows of the source width.
    const tmp = try gpa.alloc(f32, stride * nh);
    defer gpa.free(tmp);
    {
        const ws = try Weights.init(gpa, src.height, out.height, filter);
        defer ws.deinit(gpa);
        const s = src.samples(T);
        const L = 8;
        const V = @Vector(L, f32);
        for (0..nh) |oy| {
            const row = tmp[oy * stride ..][0..stride];
            const wv = ws.w[ws.offset[oy]..][0..ws.count[oy]];
            const top: usize = ws.left[oy];
            var x: usize = 0;
            while (x + L <= stride) : (x += L) {
                var acc: V = @splat(0);
                for (wv, 0..) |k, i| {
                    const in: @Vector(L, T) = s[(top + i) * stride + x ..][0..L].*;
                    const f: V = if (T == f32) in else @floatFromInt(in);
                    acc += f * @as(V, @splat(k));
                }
                row[x..][0..L].* = acc;
            }
            while (x < stride) : (x += 1) {
                var acc: f32 = 0;
                for (wv, 0..) |k, i| acc += ops.toF32(s[(top + i) * stride + x]) * k;
                row[x] = acc;
            }
        }
    }

    // Horizontal: clamp to the sample range, round to the sample type.
    {
        const ws = try Weights.init(gpa, src.width, out.width, filter);
        defer ws.deinit(gpa);
        const d = out.samples(T);
        const max = ops.toF32(ops.maxValue(T));
        const ostride = nw * n;
        for (0..nh) |y| {
            const row = tmp[y * stride ..][0..stride];
            const orow = d[y * ostride ..][0..ostride];
            for (0..nw) |ox| {
                const wv = ws.w[ws.offset[ox]..][0..ws.count[ox]];
                const left: usize = ws.left[ox];
                var acc: [n]f32 = @splat(0);
                for (wv, 0..) |k, i| {
                    const p = row[(left + i) * n ..][0..n];
                    inline for (0..n) |c| acc[c] += p[c] * k;
                }
                inline for (0..n) |c| {
                    const v = std.math.clamp(acc[c], 0, max);
                    orow[ox * n + c] = if (T == f32) v else ops.roundCast(T, v);
                }
            }
        }
    }
}

/// image-rs `resize_dimensions`.
pub fn resizeDimensions(width: u32, height: u32, nwidth: u32, nheight: u32, fill: bool) [2]u32 {
    const wratio = @as(f64, @floatFromInt(nwidth)) / @as(f64, @floatFromInt(width));
    const hratio = @as(f64, @floatFromInt(nheight)) / @as(f64, @floatFromInt(height));
    const ratio = if (fill) @max(wratio, hratio) else @min(wratio, hratio);
    const nw = @max(ops.satCast(u64, @round(@as(f64, @floatFromInt(width)) * ratio)), 1);
    const nh = @max(ops.satCast(u64, @round(@as(f64, @floatFromInt(height)) * ratio)), 1);
    const max32: u64 = std.math.maxInt(u32);
    if (nw > max32) {
        const r = @as(f64, @floatFromInt(max32)) / @as(f64, @floatFromInt(width));
        return .{ std.math.maxInt(u32), @max(ops.satCast(u32, @round(@as(f64, @floatFromInt(height)) * r)), 1) };
    } else if (nh > max32) {
        const r = @as(f64, @floatFromInt(max32)) / @as(f64, @floatFromInt(height));
        return .{ @max(ops.satCast(u32, @round(@as(f64, @floatFromInt(width)) * r)), 1), std.math.maxInt(u32) };
    }
    return .{ @intCast(nw), @intCast(nh) };
}

/// Upstream's default height: `(width as f32 / raw_w as f32 * raw_h as f32) as u32`.
pub fn defaultHeight(width: u32, raw_w: u32, raw_h: u32) u32 {
    return ops.satCast(u32, @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(raw_w)) * @as(f32, @floatFromInt(raw_h)));
}

/// Upstream `resize()`: Cover = `resize_to_fill`, Fill = `resize_exact`,
/// Inside = `resize`.
pub fn resize(gpa: Allocator, src: Image, width: u32, height: u32, filter: Filter, fit: Fit) !Image {
    switch (fit) {
        .Fill => return resizeExact(gpa, src, width, height, filter),
        .Inside => {
            if (width == src.width and height == src.height) return src.clone();
            const d = resizeDimensions(src.width, src.height, width, height, false);
            return resizeExact(gpa, src, d[0], d[1], filter);
        },
        .Cover => {
            const d = resizeDimensions(src.width, src.height, width, height, true);
            var mid = try resizeExact(gpa, src, d[0], d[1], filter);
            defer mid.deinit();
            const ratio = @as(u64, mid.width) * height;
            const nratio = @as(u64, width) * mid.height;
            // `DynamicImage::crop` (clamped like `crop_imm`); the subtraction
            // cannot underflow since `mid` covers the requested box.
            return if (nratio > ratio)
                ops.crop(mid, 0, (mid.height -| height) / 2, width, height)
            else
                ops.crop(mid, (mid.width -| width) / 2, 0, width, height);
        },
    }
}

// --- fast_image_resize ------------------------------------------------------------

fn fastKernel(filter: FastFilter, x_: f64) f64 {
    var x = x_;
    switch (filter) {
        .Box => return if (x > -0.5 and x <= 0.5) 1 else 0,
        .Bilinear => {
            x = @abs(x);
            return if (x < 1) 1 - x else 0;
        },
        .Hamming => {
            x = @abs(x);
            if (x == 0) return 1;
            if (x >= 1) return 0;
            x *= std.math.pi;
            return (0.54 + 0.46 * libm.cos(x)) * libm.sin(x) / x;
        },
        .CatmullRom => {
            const A: f64 = -0.5;
            x = @abs(x);
            if (x < 1) return ((A + 2) * x - (A + 3)) * x * x + 1;
            if (x < 2) return (((x - 5) * x + 8) * x - 4) * A;
            return 0;
        },
        .Mitchell => {
            x = @abs(x);
            if (x < 1) return (7 * x / 6 - 2) * x * x + 16.0 / 18.0;
            if (x < 2) return ((2 - 7 * x / 18) * x - 10.0 / 3.0) * x + 16.0 / 9.0;
            return 0;
        },
        .Lanczos3 => return if (x >= -3 and x < 3) sinc64(x) * sinc64(x / 3) else 0,
    }
}

fn sinc64(x_: f64) f64 {
    if (x_ == 0) return 1;
    const x = x_ * std.math.pi;
    return libm.sin(x) / x;
}

fn fastSupport(filter: FastFilter) f64 {
    return switch (filter) {
        .Box => 0.5,
        .Bilinear, .Hamming => 1,
        .CatmullRom, .Mitchell => 2,
        .Lanczos3 => 3,
    };
}

/// fir `precompute_coefficients` (adaptive kernel size) followed by
/// `Normalizer16`: i16 weights with `precision` fractional bits.
const Coeffs = struct {
    start: []u32,
    size: []u32,
    window: usize,
    values: []i16,
    precision: u5,
    min_start: u32,
    max_end: u32,

    fn init(gpa: Allocator, in_size: u32, in0: f64, in1: f64, out_size: u32, filter: FastFilter) !Coeffs {
        const scale = (in1 - in0) / @as(f64, @floatFromInt(out_size));
        const filter_scale = @max(scale, 1.0);
        const radius = fastSupport(filter) * filter_scale;
        const window = @as(usize, ops.satCast(usize, @ceil(radius))) * 2 + 1;
        const recip = 1.0 / filter_scale;
        const f = try gpa.alloc(f64, window * out_size);
        defer gpa.free(f);
        @memset(f, 0);
        var self: Coeffs = .{
            .start = try gpa.alloc(u32, out_size),
            .size = try gpa.alloc(u32, out_size),
            .window = window,
            .values = try gpa.alloc(i16, window * out_size),
            .precision = 0,
            .min_start = std.math.maxInt(u32),
            .max_end = 0,
        };
        for (0..out_size) |o| {
            const in_center = in0 + (@as(f64, @floatFromInt(o)) + 0.5) * scale;
            const x_min: u32 = ops.satCast(u32, @max(@floor(in_center - radius), 0));
            const x_max: u32 = ops.satCast(u32, @min(@ceil(in_center + radius), @as(f64, @floatFromInt(in_size))));
            const center = in_center - 0.5;
            const row = f[o * window ..][0..window];
            var n: usize = 0;
            var ww: f64 = 0;
            var bound_start = x_min;
            var bound_end = x_max;
            var x = x_min;
            while (x < x_max) : (x += 1) {
                const wv = fastKernel(filter, (@as(f64, @floatFromInt(x)) - center) * recip);
                if (x == bound_start and wv == 0) {
                    bound_start += 1;
                } else {
                    row[n] = wv;
                    n += 1;
                    ww += wv;
                }
            }
            var k = n;
            while (k > 0) {
                k -= 1;
                if (bound_end <= bound_start or row[k] != 0) break;
                bound_end -= 1;
            }
            if (ww != 0) {
                for (row[0..n]) |*v| v.* /= ww;
            }
            self.start[o] = bound_start;
            self.size[o] = bound_end - bound_start;
            self.min_start = @min(self.min_start, bound_start);
            self.max_end = @max(self.max_end, bound_end);
        }
        if (out_size == 0) self.min_start = 0;

        var max_weight: f64 = 0;
        for (f) |v| max_weight = @max(max_weight, v);
        var precision: u5 = 0;
        for (0..22) |p| {
            precision = @intCast(p);
            const next: i64 = ops.satCast(i32, @round(max_weight * @as(f64, @floatFromInt(@as(i64, 1) << @intCast(p + 1)))));
            if (next >= (1 << 15)) break;
        }
        self.precision = precision;
        const s: f64 = @floatFromInt(@as(i64, 1) << precision);
        for (f, self.values) |v, *d| d.* = ops.roundCast(i16, v * s);
        return self;
    }

    fn deinit(self: Coeffs, gpa: Allocator) void {
        gpa.free(self.start);
        gpa.free(self.size);
        gpa.free(self.values);
    }

    fn chunk(self: Coeffs, o: usize) []const i16 {
        return self.values[o * self.window ..][0..self.size[o]];
    }
};

inline fn clip8(v: i32, precision: u5) u8 {
    return @intCast(std.math.clamp(v >> precision, 0, 255));
}

/// Vertical pass over RGBA8 rows: `dst` is `dst_w` pixels wide, read from
/// source column `x0`.
fn vertPass(src: []const u8, src_w: usize, dst: []u8, dst_w: usize, dst_h: usize, x0: usize, c: Coeffs) void {
    const stride = src_w * 4;
    const n = dst_w * 4;
    const initial: i32 = @as(i32, 1) << (c.precision - 1);
    const L = 16;
    const V = @Vector(L, i32);
    for (0..dst_h) |oy| {
        const ks = c.chunk(oy);
        const y0: usize = c.start[oy];
        const out = dst[oy * n ..][0..n];
        var k: usize = 0;
        while (k + L <= n) : (k += L) {
            var acc: V = @splat(initial);
            for (ks, 0..) |w, i| {
                const in: @Vector(L, u8) = src[(y0 + i) * stride + x0 * 4 + k ..][0..L].*;
                // i16 x i16 -> i32: SSE2's pmullw / pmulhw (or pmaddwd),
                // where an i32 multiply would need SSE4.1.
                const a: @Vector(L, i16) = in;
                const b: @Vector(L, i16) = @splat(w);
                acc += @as(V, a) * @as(V, b);
            }
            const shifted = acc >> @splat(c.precision);
            const clamped = @min(@max(shifted, @as(V, @splat(0))), @as(V, @splat(255)));
            out[k..][0..L].* = @as(@Vector(L, u8), @intCast(clamped));
        }
        while (k < n) : (k += 1) {
            var acc: i32 = initial;
            for (ks, 0..) |w, i| acc += @as(i32, src[(y0 + i) * stride + x0 * 4 + k]) * w;
            out[k] = clip8(acc, c.precision);
        }
    }
}

/// Horizontal pass over RGBA8 rows, reading source rows from `y0`.
fn horizPass(src: []const u8, src_w: usize, dst: []u8, dst_w: usize, dst_h: usize, y0: usize, c: Coeffs) void {
    const initial: i32 = @as(i32, 1) << (c.precision - 1);
    const V = @Vector(4, i32);
    const V16 = @Vector(16, i32);
    for (0..dst_h) |y| {
        const row = src[(y0 + y) * src_w * 4 ..][0 .. src_w * 4];
        const out = dst[y * dst_w * 4 ..][0 .. dst_w * 4];
        for (0..dst_w) |ox| {
            const ks = c.chunk(ox);
            const x0: usize = c.start[ox];
            // Four taps (16 samples) per step, then the four partial sums.
            var acc16: V16 = @splat(0);
            var i: usize = 0;
            while (i + 4 <= ks.len) : (i += 4) {
                const p: @Vector(16, u8) = row[(x0 + i) * 4 ..][0..16].*;
                const kq: @Vector(4, i16) = ks[i..][0..4].*;
                const kv: @Vector(16, i16) = @shuffle(i16, kq, undefined, [16]i32{ 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3 });
                const a: @Vector(16, i16) = p;
                acc16 += @as(V16, a) * @as(V16, kv);
            }
            var acc: V = @as(V, @splat(initial)) + @shuffle(i32, acc16, undefined, [4]i32{ 0, 1, 2, 3 }) +
                @shuffle(i32, acc16, undefined, [4]i32{ 4, 5, 6, 7 }) + @shuffle(i32, acc16, undefined, [4]i32{ 8, 9, 10, 11 }) +
                @shuffle(i32, acc16, undefined, [4]i32{ 12, 13, 14, 15 });
            while (i < ks.len) : (i += 1) {
                const p: @Vector(4, u8) = row[(x0 + i) * 4 ..][0..4].*;
                const a: @Vector(4, i16) = p;
                acc += @as(V, a) * @as(V, @as(@Vector(4, i16), @splat(ks[i])));
            }
            const shifted = acc >> @splat(c.precision);
            const clamped = @min(@max(shifted, @as(V, @splat(0))), @as(V, @splat(255)));
            out[ox * 4 ..][0..4].* = @as(@Vector(4, u8), @intCast(clamped));
        }
    }
}

/// fir `mul_div_255`.
inline fn mulDiv255(a: u8, b: u8) u8 {
    const t = @as(u32, a) * b + 128;
    return @intCast(((t >> 8) + t) >> 8);
}

const recip_alpha: [256]u32 = blk: {
    var r: [256]u32 = undefined;
    r[0] = 0;
    const scaled_max: u32 = 255 * (1 << 9);
    for (1..256) |i| r[i] = ((scaled_max / i) + 1) >> 1;
    break :blk r;
};

/// fir `multiply_alpha_inplace` (U8x4): 8 pixels per step in u16 lanes;
/// opaque runs are left as they are (`mul_div_255(c, 255) == c`).
pub fn multiplyAlpha(px: []u8) void {
    const N = 8;
    const alpha_idx = comptime blk: {
        var m: [N * 4]i32 = undefined;
        for (0..N * 4) |k| m[k] = @intCast((k / 4) * 4 + 3);
        break :blk m;
    };
    const is_alpha: @Vector(N * 4, bool) = comptime blk: {
        var m: [N * 4]bool = undefined;
        for (0..N * 4) |k| m[k] = k % 4 == 3;
        break :blk m;
    };
    const W = @Vector(N * 4, u16);
    var i: usize = 0;
    while (i + N * 4 <= px.len) : (i += N * 4) {
        const p: @Vector(N * 4, u8) = px[i..][0 .. N * 4].*;
        const a = @shuffle(u8, p, undefined, alpha_idx);
        if (@reduce(.And, a == @as(@Vector(N * 4, u8), @splat(255)))) continue;
        const t = @as(W, p) * @as(W, a) + @as(W, @splat(128));
        const r = ((t >> @splat(8)) + t) >> @splat(8);
        px[i..][0 .. N * 4].* = @select(u8, is_alpha, p, @as(@Vector(N * 4, u8), @intCast(r)));
    }
    while (i < px.len) : (i += 4) {
        const a = px[i + 3];
        inline for (0..3) |c| px[i + c] = mulDiv255(px[i + c], a);
    }
}

/// fir `divide_alpha_inplace` (U8x4): 4 pixels per step in u32 lanes;
/// opaque runs are left as they are (the reciprocal of 255 is exactly 1).
pub fn divideAlpha(px: []u8) void {
    const is_alpha: @Vector(16, bool) = comptime blk: {
        var m: [16]bool = undefined;
        for (0..16) |k| m[k] = k % 4 == 3;
        break :blk m;
    };
    const U = @Vector(16, u32);
    var i: usize = 0;
    while (i + 16 <= px.len) : (i += 16) {
        const p: @Vector(16, u8) = px[i..][0..16].*;
        const a0 = p[3];
        const a1 = p[7];
        const a2 = p[11];
        const a3 = p[15];
        if (a0 & a1 & a2 & a3 == 255) continue;
        const r0 = recip_alpha[a0];
        const r1 = recip_alpha[a1];
        const r2 = recip_alpha[a2];
        const r3 = recip_alpha[a3];
        const rv: U = .{ r0, r0, r0, r0, r1, r1, r1, r1, r2, r2, r2, r2, r3, r3, r3, r3 };
        const q = @min((@as(U, p) * rv + @as(U, @splat(128))) >> @splat(8), @as(U, @splat(255)));
        px[i..][0..16].* = @select(u8, is_alpha, p, @as(@Vector(16, u8), @intCast(q)));
    }
    while (i < px.len) : (i += 4) {
        const r = recip_alpha[px[i + 3]];
        inline for (0..3) |c| px[i + c] = @intCast(@min((@as(u32, px[i + c]) * r + 128) >> 8, 255));
    }
}

const CropBox = struct { left: f64, top: f64, width: f64, height: f64 };

/// fir `CropBox::fit_src_into_dst_size`.
fn fitSrcIntoDst(sw: u32, sh: u32, dw: u32, dh: u32, cx_: f64, cy_: f64) CropBox {
    const w: f64 = @floatFromInt(sw);
    const h: f64 = @floatFromInt(sh);
    if (sw == 0 or sh == 0 or dw == 0 or dh == 0) return .{ .left = 0, .top = 0, .width = w, .height = h };
    const cx = std.math.clamp(cx_, 0, 1);
    const cy = std.math.clamp(cy_, 0, 1);
    const image_ratio = w / h;
    const required = @as(f64, @floatFromInt(dw)) / @as(f64, @floatFromInt(dh));
    var cw: f64 = undefined;
    var ch: f64 = undefined;
    if (@abs(image_ratio - required) < std.math.floatEps(f64)) {
        cw = w;
        ch = h;
    } else if (image_ratio >= required) {
        cw = required * h;
        ch = h;
    } else {
        cw = w;
        ch = w / required;
    }
    return .{ .left = (w - cw) * cx, .top = (h - ch) * cy, .width = cw, .height = ch };
}

pub const FastOptions = struct {
    width: u32,
    height: ?u32 = null,
    filter: FastFilter = .Lanczos3,
    fit: Fit = .Cover,
};

/// Upstream `fast_resize`: RGBA8 out. Alpha is premultiplied by upstream
/// before calling the resizer, and again by the resizer itself (its
/// default `mul_div_alpha`), then divided twice; the result is
/// reproduced as is. `Cover` passes `(dst_w / 2, dst_h / 2)` as the
/// centering, which fir clamps to 1.0, so the crop keeps the right/bottom
/// edge rather than the centre.
pub fn fastResize(gpa: Allocator, src: Image, opts: FastOptions) !Image {
    var rgba = try image.convert(src, .Rgba8);
    defer rgba.deinit();
    multiplyAlpha(rgba.data);

    var dw = opts.width;
    var dh = opts.height orelse defaultHeight(opts.width, src.width, src.height);
    var crop: CropBox = .{ .left = 0, .top = 0, .width = @floatFromInt(src.width), .height = @floatFromInt(src.height) };
    switch (opts.fit) {
        .Cover => crop = fitSrcIntoDst(src.width, src.height, dw, dh, @as(f64, @floatFromInt(dw)) / 2.0, @as(f64, @floatFromInt(dh)) / 2.0),
        .Fill => {},
        .Inside => {
            const d = resizeDimensions(src.width, src.height, dw, dh, false);
            dw = d[0];
            dh = d[1];
        },
    }
    var out = try Image.initZeroed(dw, dh, .Rgba8);
    errdefer out.deinit();
    if (crop.width == 0 or crop.height == 0 or dw == 0 or dh == 0) return out;

    const integral = crop.left == @round(crop.left) and crop.top == @round(crop.top) and
        crop.width == @round(crop.width) and crop.height == @round(crop.height);
    if (integral and @as(f64, @floatFromInt(dw)) == crop.width and @as(f64, @floatFromInt(dh)) == crop.height) {
        // fir `copy_image`.
        const l: usize = ops.satCast(usize, crop.left);
        const t: usize = ops.satCast(usize, crop.top);
        for (0..dh) |y| @memcpy(out.data[y * dw * 4 ..][0 .. dw * 4], rgba.data[((t + y) * src.width + l) * 4 ..][0 .. dw * 4]);
        divideAlpha(out.data);
        return out;
    }

    // The resizer's own premultiplication.
    multiplyAlpha(rgba.data);

    const need_h = @as(f64, @floatFromInt(dw)) != crop.width or crop.left != @round(crop.left);
    const need_v = @as(f64, @floatFromInt(dh)) != crop.height or crop.top != @round(crop.top);
    const sw: usize = src.width;
    if (need_h and need_v) {
        var hc = try Coeffs.init(gpa, src.width, crop.left, crop.left + crop.width, dw, opts.filter);
        defer hc.deinit(gpa);
        const vc = try Coeffs.init(gpa, src.height, crop.top, crop.top + crop.height, dh, opts.filter);
        defer vc.deinit(gpa);
        const x_first = hc.min_start;
        const tw: usize = hc.max_end - x_first;
        const tmp = try gpa.alloc(u8, tw * dh * 4);
        defer gpa.free(tmp);
        vertPass(rgba.data, sw, tmp, tw, dh, x_first, vc);
        for (hc.start) |*s| s.* -= x_first;
        horizPass(tmp, tw, out.data, dw, dh, 0, hc);
    } else if (need_h) {
        const hc = try Coeffs.init(gpa, src.width, crop.left, crop.left + crop.width, dw, opts.filter);
        defer hc.deinit(gpa);
        horizPass(rgba.data, sw, out.data, dw, dh, ops.satCast(usize, crop.top), hc);
    } else if (need_v) {
        const vc = try Coeffs.init(gpa, src.height, crop.top, crop.top + crop.height, dh, opts.filter);
        defer vc.deinit(gpa);
        vertPass(rgba.data, sw, out.data, dw, dh, ops.satCast(usize, crop.left), vc);
    }
    divideAlpha(out.data);
    // Upstream's own divide.
    divideAlpha(out.data);
    return out;
}

test "image-rs resize keeps a flat image flat" {
    var img = try Image.init(7, 5, .Rgb8);
    defer img.deinit();
    @memset(img.data, 77);
    var r = try resizeExact(std.testing.allocator, img, 3, 9, .Lanczos3);
    defer r.deinit();
    for (r.data) |b| try std.testing.expectEqual(@as(u8, 77), b);
    var f = try resize(std.testing.allocator, img, 4, 4, .Triangle, .Cover);
    defer f.deinit();
    try std.testing.expectEqual(@as(u32, 4), f.width);
    try std.testing.expectEqual(@as(u32, 4), f.height);
}

test "vector alpha multiply / divide match the scalar formulas" {
    var buf: [256 * 4 * 3]u8 = undefined;
    for (0..buf.len / 4) |k| buf[k * 4 ..][0..4].* = .{ @truncate(k * 7), @truncate(k * 13), @truncate(k * 31), @truncate(k) };
    var expect = buf;
    var j: usize = 0;
    while (j < expect.len) : (j += 4) inline for (0..3) |c| {
        expect[j + c] = mulDiv255(expect[j + c], expect[j + 3]);
    };
    multiplyAlpha(&buf);
    try std.testing.expectEqualSlices(u8, &expect, &buf);
    j = 0;
    while (j < expect.len) : (j += 4) {
        const r = recip_alpha[expect[j + 3]];
        inline for (0..3) |c| expect[j + c] = @intCast(@min((@as(u32, expect[j + c]) * r + 128) >> 8, 255));
    }
    divideAlpha(&buf);
    try std.testing.expectEqualSlices(u8, &expect, &buf);
}

test "fast resize keeps a flat opaque image flat" {
    var img = try Image.init(40, 30, .Rgba8);
    defer img.deinit();
    var i: usize = 0;
    while (i < img.data.len) : (i += 4) img.data[i..][0..4].* = .{ 10, 200, 33, 255 };
    for ([_]FastFilter{ .Box, .Bilinear, .Hamming, .CatmullRom, .Mitchell, .Lanczos3 }) |f| {
        for ([_]Fit{ .Cover, .Fill, .Inside }) |fit| {
            var r = try fastResize(std.testing.allocator, img, .{ .width = 17, .height = 9, .filter = f, .fit = fit });
            defer r.deinit();
            var j: usize = 0;
            while (j < r.data.len) : (j += 4) try std.testing.expectEqualSlices(u8, &.{ 10, 200, 33, 255 }, r.data[j..][0..4]);
        }
    }
}
