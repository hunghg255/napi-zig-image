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
const simd = @import("simd.zig");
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
        const args: ResizeVertArgs = .{
            .src = src.data.ptr,
            .stride = stride,
            .dst = tmp.ptr,
            .dst_h = nh,
            .left = ws.left.ptr,
            .count = ws.count.ptr,
            .offset = ws.offset.ptr,
            .weights = ws.w.ptr,
        };
        const k = simd.get();
        const f = switch (T) {
            u8 => k.resize_vert_u8,
            u16 => k.resize_vert_u16,
            else => k.resize_vert_f32,
        };
        f(&args);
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
                    orow[ox * n + c] = if (T == f32) std.math.clamp(acc[c], 0, max) else ops.roundCast(T, ops.clampF(acc[c], 0, max));
                }
            }
        }
    }
}

/// The arguments of the dispatched vertical pass of `resizeExact`
/// (`simd.Kernels.resize_vert_*`).
pub const ResizeVertArgs = extern struct {
    src: [*]const u8,
    /// Samples per row.
    stride: usize,
    dst: [*]f32,
    dst_h: usize,
    left: [*]const u32,
    count: [*]const u32,
    offset: [*]const usize,
    weights: [*]const f32,
};

/// The vertical pass of `resizeExact` over samples of type `T`: f32 rows
/// of the source width, each the weighted sum of `count` source rows (in
/// order, without FMA, so every level computes the same floats).
pub fn ResizeVert(comptime T: type) type {
    return struct {
        pub fn run(a: *const ResizeVertArgs) callconv(.c) void {
            const s: [*]const T = @ptrCast(@alignCast(a.src));
            const stride = a.stride;
            // Four registers of f32 per step.
            const L = simd.vector_bytes;
            const V = @Vector(L, f32);
            for (0..a.dst_h) |oy| {
                const row = a.dst[oy * stride ..][0..stride];
                const wv = a.weights[a.offset[oy]..][0..a.count[oy]];
                const top: usize = a.left[oy];
                var x: usize = 0;
                while (x + L <= stride) : (x += L) {
                    var acc: V = @splat(0);
                    for (wv, 0..) |k, i| {
                        const in: @Vector(L, T) = s[(top + i) * stride + x ..][0..L].*;
                        const f: V = if (T == f32) in else simd.toF32(L, T, in);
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
    };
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

/// The arguments of the dispatched vertical pass (`simd.Kernels`).
pub const FastVertArgs = extern struct {
    /// First sample of the first source row to read (column `x0`).
    src: [*]const u8,
    src_stride: usize,
    dst: [*]u8,
    /// Bytes per destination row (a multiple of 4).
    dst_row: usize,
    dst_h: usize,
    start: [*]const u32,
    size: [*]const u32,
    window: usize,
    values: [*]const i16,
    precision: u32,
};

/// The arguments of the dispatched horizontal pass. `kpairs` holds the
/// weights of each output pixel as pairs, each pair repeated for the four
/// channels (`k0 k1 k0 k1 k0 k1 k0 k1`), `kstride` i16 apart; an odd last
/// weight is paired with 0.
pub const FastHorizArgs = extern struct {
    src: [*]const u8,
    src_stride: usize,
    dst: [*]u8,
    dst_w: usize,
    dst_h: usize,
    start: [*]const u32,
    size: [*]const u32,
    kpairs: [*]const i16,
    kstride: usize,
    precision: u32,
};

/// Vertical pass over RGBA8 rows: `dst` is `dst_w` pixels wide, read from
/// source column `x0`.
fn vertPass(src: []const u8, src_w: usize, dst: []u8, dst_w: usize, dst_h: usize, x0: usize, c: Coeffs) void {
    const args: FastVertArgs = .{
        .src = src[x0 * 4 ..].ptr,
        .src_stride = src_w * 4,
        .dst = dst.ptr,
        .dst_row = dst_w * 4,
        .dst_h = dst_h,
        .start = c.start.ptr,
        .size = c.size.ptr,
        .window = c.window,
        .values = c.values.ptr,
        .precision = c.precision,
    };
    simd.get().fast_vert(&args);
}

/// Horizontal pass over RGBA8 rows, reading source rows from `y0`.
fn horizPass(gpa: Allocator, src: []const u8, src_w: usize, dst: []u8, dst_w: usize, dst_h: usize, y0: usize, c: Coeffs) !void {
    const pairs = (c.window + 1) / 2;
    const kstride = pairs * 8;
    const kp = try gpa.alloc(i16, kstride * dst_w);
    defer gpa.free(kp);
    @memset(kp, 0);
    for (0..dst_w) |ox| {
        const ks = c.chunk(ox);
        const d = kp[ox * kstride ..][0..kstride];
        for (ks, 0..) |k, i| {
            const at = (i / 2) * 8 + i % 2;
            inline for (0..4) |ch| d[at + 2 * ch] = k;
        }
    }
    const args: FastHorizArgs = .{
        .src = src[y0 * src_w * 4 ..].ptr,
        .src_stride = src_w * 4,
        .dst = dst.ptr,
        .dst_w = dst_w,
        .dst_h = dst_h,
        .start = c.start.ptr,
        .size = c.size.ptr,
        .kpairs = kp.ptr,
        .kstride = kstride,
        .precision = c.precision,
    };
    simd.get().fast_horiz(&args);
}

/// The output samples: `acc >> precision`, clamped to 0..255.
inline fn pack(comptime n: usize, acc: @Vector(n, i32), precision: u5) @Vector(n, u8) {
    // (WebAssembly: LLVM shifts lane by lane by a run-time amount it does
    // not see is the same for every lane; a constant one is one instruction.)
    const shifted = if (comptime @import("builtin").cpu.arch.isWasm()) switch (precision) {
        inline else => |p| acc >> @splat(p),
    } else acc >> @splat(precision);
    const zero: @Vector(n, i32) = @splat(0);
    const max: @Vector(n, i32) = @splat(255);
    return @intCast(@min(@max(shifted, zero), max));
}

/// Interleaves two vectors: `a0 b0 a1 b1 ...`.
fn interleaveMask(comptime n: usize) [2 * n]i32 {
    @setEvalBranchQuota(100_000);
    var m: [2 * n]i32 = undefined;
    for (0..n) |i| {
        m[2 * i] = @intCast(i);
        m[2 * i + 1] = ~@as(i32, @intCast(i));
    }
    return m;
}

/// `n` output samples of one destination row: two source rows per
/// `pmaddwd` (`row0[x] * k0 + row1[x] * k1`).
inline fn vertChunk(comptime n: usize, src: [*]const u8, stride: usize, ks: []const i16, precision: u5, out: [*]u8) void {
    const I = @Vector(n, i32);
    const W = @Vector(2 * n, i16);
    const mask = comptime interleaveMask(n);
    var acc: I = @splat(@as(i32, 1) << (precision - 1));
    var p = src;
    var i: usize = 0;
    while (i + 2 <= ks.len) : (i += 2) {
        const r0: @Vector(n, u8) = p[0..n].*;
        const r1: @Vector(n, u8) = p[stride..][0..n].*;
        const px: W = @shuffle(u8, r0, r1, mask);
        const kk: W = @shuffle(i16, @Vector(2, i16){ ks[i], ks[i + 1] }, undefined, pairMask(n));
        acc += simd.madd(n, px, kk);
        p += 2 * stride;
    }
    if (i < ks.len) {
        const r0: @Vector(n, u8) = p[0..n].*;
        const px: W = @shuffle(u8, r0, @as(@Vector(n, u8), @splat(0)), mask);
        const kk: W = @shuffle(i16, @Vector(2, i16){ ks[i], 0 }, undefined, pairMask(n));
        acc += simd.madd(n, px, kk);
    }
    out[0..n].* = pack(n, acc, precision);
}

fn pairMask(comptime n: usize) [2 * n]i32 {
    @setEvalBranchQuota(100_000);
    var m: [2 * n]i32 = undefined;
    for (0..2 * n) |i| m[i] = @intCast(i % 2);
    return m;
}

/// The vertical pass (`simd.Kernels.fast_vert`).
pub fn fastVertC(a: *const FastVertArgs) callconv(.c) void {
    const precision: u5 = @intCast(a.precision);
    const n = a.dst_row;
    const big = simd.vector_bytes * 2;
    for (0..a.dst_h) |oy| {
        const ks = a.values[oy * a.window ..][0..a.size[oy]];
        const src = a.src + a.start[oy] * a.src_stride;
        const out = a.dst + oy * n;
        var k: usize = 0;
        while (k + big <= n) : (k += big) vertChunk(big, src + k, a.src_stride, ks, precision, out + k);
        while (k + 16 <= n) : (k += 16) vertChunk(16, src + k, a.src_stride, ks, precision, out + k);
        while (k + 4 <= n) : (k += 4) vertChunk(4, src + k, a.src_stride, ks, precision, out + k);
    }
}

/// Byte shuffle of `t` RGBA pixels into channel pairs of consecutive
/// pixels: `r0 r1 g0 g1 b0 b1 a0 a1 r2 r3 ...`.
fn channelPairMask(comptime t: usize) [4 * t]i32 {
    @setEvalBranchQuota(100_000);
    var m: [4 * t]i32 = undefined;
    for (0..t / 2) |pair| {
        for (0..4) |ch| {
            m[pair * 8 + ch * 2] = @intCast(pair * 8 + ch);
            m[pair * 8 + ch * 2 + 1] = @intCast(pair * 8 + 4 + ch);
        }
    }
    return m;
}

/// The sum of the 4-lane groups of `v`.
inline fn sum4(comptime n: usize, v: @Vector(n, i32)) @Vector(4, i32) {
    if (n == 4) return v;
    const h = n / 2;
    const lo: @Vector(h, i32) = @shuffle(i32, v, undefined, std.simd.iota(i32, h));
    const hi: @Vector(h, i32) = @shuffle(i32, v, undefined, std.simd.iota(i32, h) + @as(@Vector(h, i32), @splat(h)));
    return sum4(h, lo + hi);
}

/// `t` taps (an even number) of one output pixel.
inline fn horizTaps(comptime t: usize, p: [*]const u8, kp: [*]const i16) @Vector(2 * t, i32) {
    const px: @Vector(4 * t, u8) = p[0 .. 4 * t].*;
    const w: @Vector(4 * t, i16) = @shuffle(u8, px, undefined, channelPairMask(t));
    return simd.madd(2 * t, w, kp[0 .. 4 * t].*);
}

/// The horizontal pass (`simd.Kernels.fast_horiz`).
pub fn fastHorizC(a: *const FastHorizArgs) callconv(.c) void {
    const precision: u5 = @intCast(a.precision);
    const initial: i32 = @as(i32, 1) << (precision - 1);
    // Taps per step: one 32-byte or 64-byte load of pixels.
    const T: usize = @max(8, simd.vector_bytes / 4);
    for (0..a.dst_h) |y| {
        const row = a.src + y * a.src_stride;
        const out = a.dst + y * a.dst_w * 4;
        for (0..a.dst_w) |ox| {
            const n: usize = a.size[ox];
            var p = row + @as(usize, a.start[ox]) * 4;
            var kp = a.kpairs + ox * a.kstride;
            var acc_big: @Vector(2 * T, i32) = @splat(0);
            var i: usize = 0;
            while (i + T <= n) : (i += T) {
                acc_big += horizTaps(T, p, kp);
                p += 4 * T;
                kp += 4 * T;
            }
            var acc: @Vector(4, i32) = sum4(2 * T, acc_big) + @as(@Vector(4, i32), @splat(initial));
            while (i + 4 <= n) {
                acc += sum4(8, horizTaps(4, p, kp));
                p += 16;
                kp += 16;
                i += 4;
            }
            if (i + 2 <= n) {
                acc += horizTaps(2, p, kp);
                p += 8;
                kp += 8;
                i += 2;
            }
            if (i < n) {
                // The last weight, paired with 0: one pixel's channels.
                const px: @Vector(4, u8) = p[0..4].*;
                const w: @Vector(8, i16) = @shuffle(u8, px, @as(@Vector(4, u8), @splat(0)), [8]i32{ 0, -1, 1, -2, 2, -3, 3, -4 });
                acc += simd.madd(4, w, kp[0..8].*);
            }
            out[ox * 4 ..][0..4].* = pack(4, acc, precision);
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
    multiplyAlphaTimes(1, px);
}

/// `multiplyAlpha` `times` times over, in one pass.
fn multiplyAlphaTimes(comptime times: usize, px: []u8) void {
    const N = 8;
    const alpha_idx = comptime blk: {
        var m: [N * 4]i32 = undefined;
        for (0..N * 4) |k| m[k] = @intCast((k / 4) * 4 + 3);
        break :blk m;
    };
    // The factor of each sample: its pixel's alpha, and 255 for the alpha
    // sample itself, which `mul_div_255(a, 255) == a` then leaves as it is
    // (no select: WebAssembly would store such a blend lane by lane).
    const alpha_lanes: @Vector(N * 4, u8) = comptime blk: {
        var m: [N * 4]u8 = undefined;
        for (0..N * 4) |k| m[k] = if (k % 4 == 3) 255 else 0;
        break :blk m;
    };
    const W = @Vector(N * 4, u16);
    var i: usize = 0;
    while (i + N * 4 <= px.len) : (i += N * 4) {
        var p: @Vector(N * 4, u8) = px[i..][0 .. N * 4].*;
        const a = @shuffle(u8, p, undefined, alpha_idx);
        if (simd.allEqual(N * 4, a, 255)) continue;
        const f: W = a | alpha_lanes;
        inline for (0..times) |_| {
            const t = @as(W, p) * f + @as(W, @splat(128));
            const r = ((t >> @splat(8)) + t) >> @splat(8);
            p = @intCast(r);
        }
        px[i..][0 .. N * 4].* = p;
    }
    while (i < px.len) : (i += 4) {
        const a = px[i + 3];
        inline for (0..3) |c| {
            inline for (0..times) |_| px[i + c] = mulDiv255(px[i + c], a);
        }
    }
}

/// Whether every alpha sample of RGBA8 pixels is 255.
fn allOpaque(px: []const u8) bool {
    const N = 64;
    const alpha_mask: @Vector(N, u8) = comptime blk: {
        var m: [N]u8 = undefined;
        for (0..N) |k| m[k] = if (k % 4 == 3) 0 else 255;
        break :blk m;
    };
    var i: usize = 0;
    while (i + N <= px.len) : (i += N) {
        const p: @Vector(N, u8) = px[i..][0..N].*;
        if (!simd.allEqual(N, p | alpha_mask, 255)) return false;
    }
    while (i < px.len) : (i += 4) if (px[i + 3] != 255) return false;
    return true;
}

/// fir `divide_alpha_inplace` (U8x4): 4 pixels per step in u32 lanes;
/// opaque runs are left as they are (the reciprocal of 255 is exactly 1).
pub fn divideAlpha(px: []u8) void {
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
        // (256 for the alpha samples, which keeps them as they are.)
        const rv: U = .{ r0, r0, r0, 256, r1, r1, r1, 256, r2, r2, r2, 256, r3, r3, r3, 256 };
        const q = @min((@as(U, p) * rv + @as(U, @splat(128))) >> @splat(8), @as(U, @splat(255)));
        px[i..][0..16].* = @as(@Vector(16, u8), @intCast(q));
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
    // Premultiplying opaque pixels changes nothing: an opaque RGBA8
    // source is read in place, and a source without alpha is only
    // converted.
    const premultiply = src.color.hasAlpha() and !(src.color == .Rgba8 and allOpaque(src.data));
    var converted: ?Image = null;
    defer if (converted) |*c| c.deinit();
    if (src.color != .Rgba8 or premultiply) converted = try image.convert(src, .Rgba8);
    // (Written only through `converted`, when there is something to
    // premultiply.)
    const pixels: []const u8 = if (converted) |c| c.data else src.data;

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
        if (premultiply) multiplyAlpha(converted.?.data);
        for (0..dh) |y| @memcpy(out.data[y * dw * 4 ..][0 .. dw * 4], pixels[((t + y) * src.width + l) * 4 ..][0 .. dw * 4]);
        divideAlpha(out.data);
        return out;
    }

    // Upstream's premultiplication, then the resizer's own.
    if (premultiply) multiplyAlphaTimes(2, converted.?.data);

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
        vertPass(pixels, sw, tmp, tw, dh, x_first, vc);
        for (hc.start) |*s| s.* -= x_first;
        try horizPass(gpa, tmp, tw, out.data, dw, dh, 0, hc);
    } else if (need_h) {
        const hc = try Coeffs.init(gpa, src.width, crop.left, crop.left + crop.width, dw, opts.filter);
        defer hc.deinit(gpa);
        try horizPass(gpa, pixels, sw, out.data, dw, dh, ops.satCast(usize, crop.top), hc);
    } else if (need_v) {
        const vc = try Coeffs.init(gpa, src.height, crop.top, crop.top + crop.height, dh, opts.filter);
        defer vc.deinit(gpa);
        vertPass(pixels, sw, out.data, dw, dh, ops.satCast(usize, crop.left), vc);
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
    var twice = buf;
    multiplyAlpha(&buf);
    try std.testing.expectEqualSlices(u8, &expect, &buf);
    multiplyAlpha(&buf);
    multiplyAlphaTimes(2, &twice);
    try std.testing.expectEqualSlices(u8, &buf, &twice);
    @memcpy(&buf, &expect);
    try std.testing.expect(!allOpaque(&buf));
    for (0..buf.len / 4) |k| twice[k * 4 + 3] = 255;
    try std.testing.expect(allOpaque(&twice));
    try std.testing.expect(!allOpaque(twice[0 .. twice.len - 4] ++ [4]u8{ 1, 2, 3, 254 }));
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

/// The convolution of the fast passes, one sample at a time.
fn refVert(a: FastVertArgs, out: []u8) void {
    const precision: u5 = @intCast(a.precision);
    for (0..a.dst_h) |oy| {
        const ks = a.values[oy * a.window ..][0..a.size[oy]];
        for (0..a.dst_row) |x| {
            var acc: i32 = @as(i32, 1) << (precision - 1);
            for (ks, 0..) |k, i| acc += @as(i32, a.src[(a.start[oy] + i) * a.src_stride + x]) * k;
            out[oy * a.dst_row + x] = clip8(acc, precision);
        }
    }
}

fn refHoriz(a: FastHorizArgs, values: []const i16, window: usize, out: []u8) void {
    const precision: u5 = @intCast(a.precision);
    for (0..a.dst_h) |y| for (0..a.dst_w) |ox| for (0..4) |ch| {
        const ks = values[ox * window ..][0..a.size[ox]];
        var acc: i32 = @as(i32, 1) << (precision - 1);
        for (ks, 0..) |k, i| acc += @as(i32, a.src[y * a.src_stride + (a.start[ox] + i) * 4 + ch]) * k;
        out[(y * a.dst_w + ox) * 4 + ch] = clip8(acc, precision);
    };
}

/// Checks every kernel table this CPU runs against the scalar reference.
pub fn checkFastKernels(gpa: Allocator, tables: []const *const simd.Kernels) !void {
    var prng: std.Random.DefaultPrng = .init(42);
    const rnd = prng.random();
    const sw = 301;
    const sh = 97;
    const src = try gpa.alloc(u8, sw * sh * 4);
    defer gpa.free(src);
    rnd.bytes(src);
    for ([_]FastFilter{ .Box, .Bilinear, .Lanczos3, .Mitchell }) |filter| for ([_][2]u32{ .{ 7, 5 }, .{ 64, 33 }, .{ 150, 90 }, .{ 299, 40 }, .{ 1, 1 } }) |d| {
        const hc = try Coeffs.init(gpa, sw, 0, sw, d[0], filter);
        defer hc.deinit(gpa);
        const vc = try Coeffs.init(gpa, sh, 0, sh, d[1], filter);
        defer vc.deinit(gpa);
        const vout = try gpa.alloc(u8, sw * 4 * d[1]);
        defer gpa.free(vout);
        const vref = try gpa.alloc(u8, sw * 4 * d[1]);
        defer gpa.free(vref);
        // Columns 3.. of the source: an odd offset and width.
        const vw = sw - 3;
        const va: FastVertArgs = .{ .src = src.ptr + 12, .src_stride = sw * 4, .dst = vout.ptr, .dst_row = vw * 4, .dst_h = d[1], .start = vc.start.ptr, .size = vc.size.ptr, .window = vc.window, .values = vc.values.ptr, .precision = vc.precision };
        refVert(va, vref);
        const pairs = (hc.window + 1) / 2;
        const kp = try gpa.alloc(i16, pairs * 8 * d[0]);
        defer gpa.free(kp);
        @memset(kp, 0);
        for (0..d[0]) |ox| for (hc.chunk(ox), 0..) |k, i| {
            inline for (0..4) |ch| kp[ox * pairs * 8 + (i / 2) * 8 + i % 2 + 2 * ch] = k;
        };
        const hout = try gpa.alloc(u8, d[0] * 4 * sh);
        defer gpa.free(hout);
        const href = try gpa.alloc(u8, d[0] * 4 * sh);
        defer gpa.free(href);
        const ha: FastHorizArgs = .{ .src = src.ptr, .src_stride = sw * 4, .dst = hout.ptr, .dst_w = d[0], .dst_h = sh, .start = hc.start.ptr, .size = hc.size.ptr, .kpairs = kp.ptr, .kstride = pairs * 8, .precision = hc.precision };
        refHoriz(ha, hc.values, hc.window, href);
        for (tables) |t| {
            @memset(vout, 0);
            t.fast_vert(&va);
            try std.testing.expectEqualSlices(u8, vref[0 .. vw * 4 * d[1]], vout[0 .. vw * 4 * d[1]]);
            @memset(hout, 0);
            t.fast_horiz(&ha);
            try std.testing.expectEqualSlices(u8, href, hout);
        }
    };
}

test "fast resize kernels match the scalar convolution at every level" {
    var buf: [3]*const simd.Kernels = undefined;
    try checkFastKernels(std.testing.allocator, simd.available(&buf));
}
