//! The palette quantizer behind `pngQuantize`: a port of upstream's
//! clean-room MIT quantizer (`quantize.rs`, `quantize_simd.rs`).
//!
//! Histogram of the (posterized) colors; if they fit, they are the palette.
//! Otherwise each color is weighted by how flat its neighbourhood is, a
//! variance-minimizing median cut seeds the palette, k-means in OkLab and a
//! split/merge pass refine it, and the pixels are remapped with an
//! activity-modulated Ostromoukhov error diffusion in linear light (or to
//! the nearest entry when dithering is off). All arithmetic is integer or
//! deterministic float, and the parallel stages reduce integer sums, so the
//! output does not depend on the thread count.
//!
//! The nearest-entry searches (the hot loops) use `@Vector` kernels with the
//! scalar scan's tie-breaking (the lowest index wins).

const std = @import("std");
const lab = @import("lab.zig");
const simd = @import("simd.zig");
const OkLab = lab.OkLab;
const Allocator = std.mem.Allocator;

pub const Rgba = [4]u8;

const max_palette = 256;
const alpha_weight: i64 = 3;
const alpha_weight_lab: i64 = 4000;

pub const Config = struct {
    max_colors: u16 = 256,
    min_quality: u8 = 70,
    kmeans_iters: u8 = 5,
    dither: bool = true,
    posterization: u8 = 0,
    merge_down: bool = false,
};

pub const Output = struct {
    palette: []Rgba,
    indices: []u8,
    quality: u8,

    pub fn deinit(self: *Output, gpa: Allocator) void {
        gpa.free(self.palette);
        gpa.free(self.indices);
    }
};

// --- colors ------------------------------------------------------------------------
// Colors are handled packed as r << 24 | g << 16 | b << 8 | a (upstream's
// `packed`, which is also its sort order).

inline fn pack(c: Rgba) u32 {
    return @as(u32, c[0]) << 24 | @as(u32, c[1]) << 16 | @as(u32, c[2]) << 8 | c[3];
}

inline fn unpack(k: u32) Rgba {
    return .{ @truncate(k >> 24), @truncate(k >> 16), @truncate(k >> 8), @truncate(k) };
}

inline fn alphaOf(k: u32) u8 {
    return @truncate(k);
}

inline fn alphaFirstKey(k: u32) u32 {
    return std.math.rotr(u32, k, 8);
}

inline fn channelOf(k: u32, ch: usize) u8 {
    return @truncate(k >> @intCast(24 - 8 * ch));
}

/// Transparent pixels collapse to 0; others lose `bits` low bits per color
/// channel.
inline fn canonicalKey(c: Rgba, bits: u8) u32 {
    if (c[3] == 0) return 0;
    const m: u8 = @truncate(@as(u16, 0xff) << @intCast(bits));
    return pack(.{ c[0] & m, c[1] & m, c[2] & m, c[3] });
}

inline fn posterize(c: Rgba, bits: u8) Rgba {
    const m: u8 = @truncate(@as(u16, 0xff) << @intCast(bits));
    return .{ c[0] & m, c[1] & m, c[2] & m, c[3] };
}

inline fn labOf(k: u32) OkLab {
    return lab.fromRgb(@truncate(k >> 24), @truncate(k >> 16), @truncate(k >> 8));
}

inline fn dist2(p: Rgba, q: Rgba) i64 {
    const wa: i64 = @as(i64, p[3]) + q[3];
    const dr: i64 = @as(i64, p[0]) - q[0];
    const dg: i64 = @as(i64, p[1]) - q[1];
    const db: i64 = @as(i64, p[2]) - q[2];
    const da: i64 = @as(i64, p[3]) - q[3];
    return @divTrunc((dr * dr + dg * dg + db * db) * wa, 510) + da * da * alpha_weight;
}

inline fn pdist(q: OkLab, qa: u8, e: OkLab, ea: u8) i64 {
    const wa: i64 = @as(i64, qa) + ea;
    const da: i64 = @as(i64, qa) - ea;
    return @divTrunc(lab.distSq(q, e) * wa, 510) + da * da * alpha_weight_lab;
}

inline fn pdistU(q: OkLab, qa: u8, e: OkLab, ea: u8) u64 {
    return @intCast(@max(pdist(q, qa, e, ea), 0));
}

// --- nearest palette entry ------------------------------------------------------------

const lanes = 8;

/// The palette in structure-of-arrays form for the search kernels.
const Soa = struct {
    len: usize,
    labs: [max_palette]OkLab,
    l: [max_palette]i32,
    a: [max_palette]i32,
    b: [max_palette]i32,
    alpha: [max_palette]u8,
    // The same as f64 (exact: every score is an integer below 2^53).
    lf: [max_palette]f64,
    af: [max_palette]f64,
    bf: [max_palette]f64,
    alf: [max_palette]f64,
    all_opaque: bool,

    fn init(s: *Soa, palette: []const u32) void {
        s.len = palette.len;
        s.all_opaque = true;
        for (palette, 0..) |k, i| {
            const o = labOf(k);
            s.labs[i] = o;
            s.l[i] = o.l;
            s.a[i] = o.a;
            s.b[i] = o.b;
            s.alpha[i] = alphaOf(k);
            s.lf[i] = @floatFromInt(o.l);
            s.af[i] = @floatFromInt(o.a);
            s.bf[i] = @floatFromInt(o.b);
            s.alf[i] = @floatFromInt(alphaOf(k));
            if (alphaOf(k) != 255) s.all_opaque = false;
        }
    }

    inline fn nearest(s: *const Soa, q: OkLab, qa: u8, skip_transparent: bool, guard: u8) usize {
        if (s.all_opaque and qa == 255) return s.opaqueArgmin(q);
        return s.generalArgmin(q, qa, skip_transparent, guard) orelse s.generalArgmin(q, qa, false, guard).?;
    }

    fn opaqueArgmin(s: *const Soa, q: OkLab) usize {
        const V = @Vector(lanes, i32);
        const n = s.len;
        const ql: V = @splat(q.l);
        const qa: V = @splat(q.a);
        const qb: V = @splat(q.b);
        const iota: V = std.simd.iota(i32, lanes);
        var min_d: V = @splat(std.math.maxInt(i32));
        var min_i: V = @splat(std.math.maxInt(i32));
        var i: usize = 0;
        while (i + lanes <= n) : (i += lanes) {
            const dl = ql - @as(V, s.l[i..][0..lanes].*);
            const da = qa - @as(V, s.a[i..][0..lanes].*);
            const db = qb - @as(V, s.b[i..][0..lanes].*);
            const d = dl * dl + da * da + db * db;
            const m = d < min_d;
            min_d = @select(i32, m, d, min_d);
            min_i = @select(i32, m, @as(V, @splat(@intCast(i))) + iota, min_i);
        }
        var best_d: i32 = std.math.maxInt(i32);
        var best: i32 = std.math.maxInt(i32);
        if (n >= lanes) {
            const ld: [lanes]i32 = min_d;
            const li: [lanes]i32 = min_i;
            best_d = ld[0];
            best = li[0];
            for (1..lanes) |k| if (ld[k] < best_d or (ld[k] == best_d and li[k] < best)) {
                best_d = ld[k];
                best = li[k];
            };
        }
        while (i < n) : (i += 1) {
            const dl = q.l - s.l[i];
            const da = q.a - s.a[i];
            const db = q.b - s.b[i];
            const d = dl * dl + da * da + db * db;
            if (d < best_d) {
                best_d = d;
                best = @intCast(i);
            }
        }
        return @intCast(best);
    }

    /// Upstream's general score (`pdist_oklab` + the dim and vanish
    /// penalties of a visible source dropping alpha), argmin over the
    /// entries; null when every entry was skipped.
    fn generalArgmin(s: *const Soa, q: OkLab, qa_u: u8, skip_transparent: bool, guard_u: u8) ?usize {
        const V = @Vector(lanes, f64);
        const n = s.len;
        const inf = std.math.inf(f64);
        const ql: V = @splat(@floatFromInt(q.l));
        const qla: V = @splat(@floatFromInt(q.a));
        const qlb: V = @splat(@floatFromInt(q.b));
        const qa: V = @splat(@floatFromInt(qa_u));
        const guard: V = @splat(@floatFromInt(guard_u));
        const zero: V = @splat(0);
        const iota: V = std.simd.iota(f64, lanes);
        var min_d: V = @splat(inf);
        var min_i: V = @splat(inf);
        var i: usize = 0;
        while (i + lanes <= n) : (i += lanes) {
            const pa: V = s.alf[i..][0..lanes].*;
            const dl = ql - @as(V, s.lf[i..][0..lanes].*);
            const da_ = qla - @as(V, s.af[i..][0..lanes].*);
            const db = qlb - @as(V, s.bf[i..][0..lanes].*);
            const de = dl * dl + da_ * da_ + db * db;
            const wa = qa + pa;
            const dal = qa - pa;
            var d = floorSmall(V, de * wa / @as(V, @splat(510.0))) + dal * dal * @as(V, @splat(4000.0));
            const drop = guard - pa;
            const dropping = guard > pa;
            d += @select(f64, dropping, @as(V, @splat(8000.0)) * drop * drop + @as(V, @splat(7.0)) * drop * drop * drop, zero);
            if (skip_transparent) d = @select(f64, pa == zero, @as(V, @splat(inf)), d);
            const m = d < min_d;
            min_d = @select(f64, m, d, min_d);
            min_i = @select(f64, m, @as(V, @splat(@floatFromInt(i))) + iota, min_i);
        }
        var best_d: i64 = std.math.maxInt(i64);
        var best: usize = std.math.maxInt(usize);
        if (n >= lanes) {
            const ld: [lanes]f64 = min_d;
            const li: [lanes]f64 = min_i;
            for (0..lanes) |k| {
                if (ld[k] == inf) continue;
                const dk: i64 = @intFromFloat(ld[k]);
                const ik: usize = @intFromFloat(li[k]);
                if (dk < best_d or (dk == best_d and ik < best)) {
                    best_d = dk;
                    best = ik;
                }
            }
        }
        const qa_i: i64 = qa_u;
        const g: i64 = guard_u;
        while (i < n) : (i += 1) {
            const pa: i64 = s.alpha[i];
            if (skip_transparent and pa == 0) continue;
            const de = lab.distSq(q, s.labs[i]);
            var d = @divTrunc(de * (qa_i + pa), 510) + (qa_i - pa) * (qa_i - pa) * alpha_weight_lab;
            if (g > pa) {
                const drop = g - pa;
                d += 8000 * drop * drop + 7 * drop * drop * drop;
            }
            if (d < best_d) {
                best_d = d;
                best = i;
            }
        }
        return if (best == std.math.maxInt(usize)) null else best;
    }
};

/// `@floor` of non-negative values below 2^52 with plain adds and a
/// compare: `@floor` on f64 vectors is a libm call per lane without
/// SSE4.1 (the portable x86-64 build).
inline fn floorSmall(comptime V: type, x: V) V {
    const magic: V = @splat(4503599627370496.0); // 2^52
    const r = (x + magic) - magic; // round to nearest
    return r - @select(f64, r > x, @as(V, @splat(1.0)), @as(V, @splat(0.0)));
}

// --- threads ----------------------------------------------------------------------------

const max_shards = 8;

fn shardCount(work: usize, threshold: usize) usize {
    // (WebAssembly: one thread, as in oxipng.zig's `threadCount`.)
    if (@import("builtin").single_threaded or @import("builtin").cpu.arch.isWasm() or work < threshold) return 1;
    const cpus = std.Thread.getCpuCount() catch 1;
    return std.math.clamp(@min(cpus, max_shards), 1, @max(work, 1));
}

/// Runs `body(ctx, shard, start, end)` over `shards` contiguous ranges of
/// `0..n` (upstream's `shard_bounds`), one thread each. Bodies must not
/// fail; a shard whose thread cannot be spawned runs on this thread.
fn forShards(n: usize, shards: usize, ctx: anytype, comptime body: anytype) void {
    const count = @max(1, @min(shards, @max(n, 1)));
    const base = n / count;
    const extra = n % count;
    var bounds: [max_shards][2]usize = undefined;
    var start: usize = 0;
    for (0..count) |i| {
        const size = base + @intFromBool(i < extra);
        bounds[i] = .{ start, start + size };
        start += size;
    }
    if (count == 1) return body(ctx, 0, 0, n);
    var threads: [max_shards]?std.Thread = @splat(null);
    for (1..count) |i| threads[i] = std.Thread.spawn(.{}, body, .{ ctx, i, bounds[i][0], bounds[i][1] }) catch null;
    body(ctx, 0, bounds[0][0], bounds[0][1]);
    for (1..count) |i| {
        if (threads[i]) |t| t.join() else body(ctx, i, bounds[i][0], bounds[i][1]);
    }
}

const par_min_pixels: usize = 1 << 16;
const par_min_entries: usize = 1 << 12;

// --- histogram -----------------------------------------------------------------------------

/// Open-addressing map from a packed color to its slot.
const KeyMap = struct {
    keys: []u32,
    slots: []u32,
    mask: usize,
    len: usize = 0,

    const empty = std.math.maxInt(u32);

    fn init(alloc: Allocator, cap_pow2: usize) Allocator.Error!KeyMap {
        const keys = try alloc.alloc(u32, cap_pow2);
        const slots = try alloc.alloc(u32, cap_pow2);
        @memset(slots, empty);
        return .{ .keys = keys, .slots = slots, .mask = cap_pow2 - 1 };
    }

    inline fn hash(k: u32) usize {
        var h: u64 = k;
        h = (h ^ (h >> 16)) *% 0x45d9f3b;
        h = (h ^ (h >> 16)) *% 0x9E3779B97F4A7C15;
        return @truncate(h >> 32);
    }

    /// The slot of `k`, or null (with `pos` set to where it would go).
    inline fn find(m: *const KeyMap, k: u32, pos: *usize) ?u32 {
        var h = hash(k) & m.mask;
        while (m.slots[h] != empty) : (h = (h + 1) & m.mask) {
            if (m.keys[h] == k) return m.slots[h];
        }
        pos.* = h;
        return null;
    }
};

const Histogram = struct {
    /// The color of each slot, in first-seen order.
    keys: std.ArrayList(u32) = .empty,
    counts: std.ArrayList(u64) = .empty,
    /// The slot of each pixel.
    pixel_slots: []u32,

    fn build(alloc: Allocator, px: []const Rgba, bits: u8) Allocator.Error!Histogram {
        var h: Histogram = .{ .pixel_slots = try alloc.alloc(u32, px.len) };
        var map = try KeyMap.init(alloc, 1 << 12);
        var last_key: u32 = 0;
        var last_slot: ?u32 = null;
        for (px, h.pixel_slots) |p, *slot| {
            const k = canonicalKey(p, bits);
            if (last_slot != null and k == last_key) {
                slot.* = last_slot.?;
                h.counts.items[last_slot.?] += 1;
                continue;
            }
            var pos: usize = undefined;
            const s = map.find(k, &pos) orelse blk: {
                const s: u32 = @intCast(h.keys.items.len);
                try h.keys.append(alloc, k);
                try h.counts.append(alloc, 0);
                map.keys[pos] = k;
                map.slots[pos] = s;
                map.len += 1;
                if (map.len * 2 > map.keys.len) map = try grow(alloc, map, h.keys.items);
                break :blk s;
            };
            h.counts.items[s] += 1;
            slot.* = s;
            last_key = k;
            last_slot = s;
        }
        return h;
    }

    fn grow(alloc: Allocator, old: KeyMap, keys: []const u32) Allocator.Error!KeyMap {
        var m = try KeyMap.init(alloc, old.keys.len * 4);
        for (keys, 0..) |k, s| {
            var pos: usize = undefined;
            _ = m.find(k, &pos);
            m.keys[pos] = k;
            m.slots[pos] = @intCast(s);
        }
        m.len = keys.len;
        alloc.free(old.keys);
        alloc.free(old.slots);
        return m;
    }
};

// --- importance -------------------------------------------------------------------------

const dither_edge_act: f32 = 2048.0;
const importance_full: i64 = 256;
const importance_mid_act: i64 = 2048;

inline fn importanceWeight(act: i64) u64 {
    return @intCast(@divTrunc(importance_full * importance_mid_act + @divTrunc(importance_full, 8) * act, importance_mid_act + act));
}

/// The largest `dist2` between a pixel's canonical color and its four
/// neighbours'.
inline fn sourceActivity(px: []const Rgba, width: usize, height: usize, x: usize, y: usize, here: Rgba, bits: u8) i64 {
    var act: i64 = 0;
    const S = struct {
        inline fn consider(p: Rgba, h: Rgba, b: u8, a: *i64) void {
            const nc: Rgba = if (p[3] == 0) .{ 0, 0, 0, 0 } else posterize(p, b);
            const d = dist2(h, nc);
            if (d > a.*) a.* = d;
        }
    };
    if (x > 0) S.consider(px[y * width + x - 1], here, bits, &act);
    if (x + 1 < width) S.consider(px[y * width + x + 1], here, bits, &act);
    if (y > 0) S.consider(px[(y - 1) * width + x], here, bits, &act);
    if (y + 1 < height) S.consider(px[(y + 1) * width + x], here, bits, &act);
    return act;
}

const ImportanceCtx = struct {
    px: []const Rgba,
    width: usize,
    height: usize,
    bits: u8,
    weights: []u16,

    fn run(c: *const ImportanceCtx, _: usize, start: usize, end: usize) void {
        for (start..end) |i| {
            const p = c.px[i];
            if (p[3] == 0) {
                c.weights[i] = 0;
                continue;
            }
            const key = unpack(canonicalKey(p, c.bits));
            const act = sourceActivity(c.px, c.width, c.height, i % c.width, i / c.width, key, c.bits);
            c.weights[i] = @intCast(importanceWeight(act));
        }
    }
};

// --- median cut ------------------------------------------------------------------------------

const ColorCount = struct {
    color: u32,
    count: u64,
    /// The uncapped weight, used for the centroids (upstream's `true_counts`).
    true_count: u64,
};

/// 32-bit WebAssembly has no 64 x 64 -> 128 multiply: LLVM calls
/// compiler_rt's general `__multi3` for every 128-bit product, which was
/// a sixth of a quantization there. The products below are mostly of
/// operands that fit in 64 bits, so they go through `mul64`, which is
/// inline and uses four native 64-bit multiplies. (Exact either way.)
const slow_i128_mul = @import("builtin").cpu.arch == .wasm32;

/// a * b exactly, as a 128-bit number.
inline fn mul64(a: u64, b: u64) u128 {
    if (!slow_i128_mul) return @as(u128, a) * b;
    return mul64Limbs(a, b);
}

inline fn mul64Limbs(a: u64, b: u64) u128 {
    const a0: u64 = @as(u32, @truncate(a));
    const a1: u64 = a >> 32;
    const b0: u64 = @as(u32, @truncate(b));
    const b1: u64 = b >> 32;
    const p00 = a0 * b0;
    const p01 = a0 * b1;
    const p10 = a1 * b0;
    const p11 = a1 * b1;
    // (At most 3 * (2^32 - 1): no overflow.)
    const mid = (p00 >> 32) + @as(u32, @truncate(p01)) + @as(u32, @truncate(p10));
    const lo = (mid << 32) | @as(u32, @truncate(p00));
    const hi = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
    return @as(u128, hi) << 64 | lo;
}

test mul64Limbs {
    var rng = std.Random.DefaultPrng.init(1);
    const r = rng.random();
    const edge = [_]u64{ 0, 1, 0xffff_ffff, 0x1_0000_0000, std.math.maxInt(u64), std.math.maxInt(u64) - 1 };
    for (edge) |a| for (edge) |b| try std.testing.expectEqual(@as(u128, a) * b, mul64Limbs(a, b));
    for (0..10000) |_| {
        const a = r.int(u64) >> r.int(u6);
        const b = r.int(u64) >> r.int(u6);
        try std.testing.expectEqual(@as(u128, a) * b, mul64Limbs(a, b));
    }
}

/// a * b, for the products of the median cut (which do not overflow).
inline fn imul(a: i128, b: i128) i128 {
    if (slow_i128_mul) {
        if (std.math.cast(i64, a)) |x| if (std.math.cast(i64, b)) |y| {
            const m: i128 = @intCast(mul64(@abs(x), @abs(y)));
            return if ((x < 0) != (y < 0)) -m else m;
        };
    }
    return a * b;
}

/// a * b as (hi, lo) 128-bit halves (upstream's `widen_mul_u128`).
inline fn mulWide(a: u128, b: u128) [2]u128 {
    const a_lo: u64 = @truncate(a);
    const a_hi: u64 = @truncate(a >> 64);
    const b_lo: u64 = @truncate(b);
    const b_hi: u64 = @truncate(b >> 64);
    const ll = mul64(a_lo, b_lo);
    const lh = mul64(a_lo, b_hi);
    const hl = mul64(a_hi, b_lo);
    const hh = mul64(a_hi, b_hi);
    const mid = lh +% hl;
    const mid_carry: u128 = @intFromBool(lh > mid);
    const lo, const c1 = @addWithOverflow(ll, mid << 64);
    const hi = hh +% (mid >> 64) +% (mid_carry << 64) +% c1;
    return .{ hi, lo };
}

/// Compares a1 / b1 with a2 / b2 exactly (b1, b2 > 0).
fn cmpRatio(a1: i128, b1: i128, a2: i128, b2: i128) std.math.Order {
    const s1 = std.math.sign(a1);
    const s2 = std.math.sign(a2);
    if (s1 != s2) return std.math.order(s1, s2);
    if (s1 == 0) return .eq;
    const l = mulWide(@abs(a1), @intCast(b2));
    const r = mulWide(@abs(a2), @intCast(b1));
    const mag = if (l[0] != r[0]) std.math.order(l[0], r[0]) else std.math.order(l[1], r[1]);
    return if (s1 < 0) mag.invert() else mag;
}

/// `v` as an f64, within a few units in the last place: a 64-bit
/// conversion when the value fits (an instruction, where the 128-bit one
/// is a compiler_rt call, which LLVM would also make for the values that
/// fit), else the two 64-bit halves.
inline fn toF64(v: i128) f64 {
    if (std.math.cast(i64, v)) |x| return @floatFromInt(x);
    const hi: i64 = @truncate(v >> 64);
    const lo: u64 = @truncate(@as(u128, @bitCast(v)));
    return @as(f64, @floatFromInt(hi)) * 0x1p64 + @as(f64, @floatFromInt(lo));
}

test toF64 {
    for ([_]i128{ 0, 1, -1, std.math.maxInt(i64), std.math.minInt(i64), 1 << 64, -(1 << 64), (1 << 100) + 12345, std.math.maxInt(i128), std.math.minInt(i128) + 1 }) |v| {
        const want: f64 = @floatFromInt(v);
        try std.testing.expectApproxEqRel(want, toF64(v), 1e-15);
    }
}

const Moments = struct {
    n: i128 = 0,
    s: [4]i128 = .{ 0, 0, 0, 0 },

    inline fn add(m: *Moments, e: ColorCount) void {
        const w: i128 = e.count;
        m.n += w;
        const c = unpack(e.color);
        const a: i128 = c[3];
        m.s[0] += imul(w, (@as(u32, c[0]) * c[3]) / 255);
        m.s[1] += imul(w, (@as(u32, c[1]) * c[3]) / 255);
        m.s[2] += imul(w, (@as(u32, c[2]) * c[3]) / 255);
        m.s[3] += imul(w, a);
    }

    inline fn sub(m: Moments, o: Moments) Moments {
        return .{ .n = m.n - o.n, .s = .{ m.s[0] - o.s[0], m.s[1] - o.s[1], m.s[2] - o.s[2], m.s[3] - o.s[3] } };
    }

    /// `termNum`, approximately.
    inline fn termApprox(m: Moments) f64 {
        var f: [4]f64 = undefined;
        for (&f, m.s) |*d, v| d.* = toF64(v);
        return f[0] * f[0] + f[1] * f[1] + f[2] * f[2] + @as(f64, @floatFromInt(alpha_weight)) * (f[3] * f[3]);
    }

    inline fn termNum(m: Moments) i128 {
        return imul(m.s[0], m.s[0]) + imul(m.s[1], m.s[1]) + imul(m.s[2], m.s[2]) + imul(alpha_weight, imul(m.s[3], m.s[3]));
    }
};

const BestSplit = struct { axis: usize, pos: usize, red_num: i128, red_den: i128 };

fn splitReduction(merit_num: i128, merit_den: i128, parent_num: i128, parent_n: i128) ?[2]i128 {
    const a = std.math.mul(i128, merit_num, parent_n) catch return null;
    const b = std.math.mul(i128, parent_num, merit_den) catch return null;
    const red_num = std.math.sub(i128, a, b) catch return null;
    if (red_num <= 0) return null;
    const red_den = std.math.mul(i128, merit_den, parent_n) catch return null;
    return .{ red_num, red_den };
}

const MCBox = struct {
    /// Owned (gpa); in the order of the best split when there is one.
    items: []ColorCount,
    pmin: u32,
    best: ?BestSplit,

    fn init(items: []ColorCount, scratch: *Scratch) MCBox {
        var pmin: u32 = std.math.maxInt(u32);
        for (items) |e| pmin = @min(pmin, e.color);
        return .{ .items = items, .pmin = pmin, .best = computeBestSplit(items, scratch) };
    }

    /// The order of each axis: (channel, packed). Buffer 0 is sorted by
    /// packed, which is also the order of axis 0 (red); the other axes are
    /// stable counting sorts of it.
    const Scratch = [4][]ColorCount;

    const AxisBest = struct { pos: usize, num: i128, den: i128 };

    const AxisJob = struct {
        scratch: *const Scratch,
        n: usize,
        total: Moments,
        result: [4]?AxisBest = @splat(null),

        fn run(j: *AxisJob, axis: usize) void {
            const sorted = j.scratch[axis][0..j.n];
            if (axis > 0) {
                var counts: [257]usize = @splat(0);
                const src = j.scratch[0][0..j.n];
                for (src) |e| counts[@as(usize, channelOf(e.color, axis)) + 1] += 1;
                for (1..257) |i| counts[i] += counts[i - 1];
                for (src) |e| {
                    const c = channelOf(e.color, axis);
                    sorted[counts[c]] = e;
                    counts[c] += 1;
                }
            }
            var left: Moments = .{};
            var best: ?AxisBest = null;
            var best_approx: f64 = 0;
            for (1..sorted.len) |pos| {
                left.add(sorted[pos - 1]);
                const right = j.total.sub(left);
                if (right.n <= 0) continue;
                // The merit is num / den = left.termNum() / left.n +
                // right.termNum() / right.n; its f64 estimate is within a
                // few parts in 10^15 of it (every term is non-negative). A position whose
                // estimate is clearly below the best so far cannot beat it;
                // the others are compared exactly, as before.
                const approx = left.termApprox() / toF64(left.n) + right.termApprox() / toF64(right.n);
                if (best != null and approx < best_approx * (1 - 1e-12)) continue;
                const merit_num = imul(left.termNum(), right.n) + imul(right.termNum(), left.n);
                const merit_den = imul(left.n, right.n);
                if (best) |ab| {
                    if (cmpRatio(merit_num, merit_den, ab.num, ab.den) != .gt) continue;
                }
                best = .{ .pos = pos, .num = merit_num, .den = merit_den };
                best_approx = approx;
            }
            j.result[axis] = best;
        }
    };

    fn computeBestSplit(items: []ColorCount, scratch: *Scratch) ?BestSplit {
        if (items.len < 2) return null;
        var total: Moments = .{};
        for (items) |e| total.add(e);
        const by_packed = scratch[0][0..items.len];
        @memcpy(by_packed, items);
        const S = struct {
            fn less(_: void, x: ColorCount, y: ColorCount) bool {
                return x.color < y.color;
            }
        };
        std.mem.sortUnstable(ColorCount, by_packed, {}, S.less);
        var job: AxisJob = .{ .scratch = scratch, .n = items.len, .total = total };
        // The axes are independent: large boxes scan them on 4 threads.
        var threads: [4]?std.Thread = @splat(null);
        if (items.len >= 1 << 13 and !@import("builtin").single_threaded and !@import("builtin").cpu.arch.isWasm()) {
            for (1..4) |axis| threads[axis] = std.Thread.spawn(.{}, AxisJob.run, .{ &job, axis }) catch null;
        }
        for (0..4) |axis| if (threads[axis] == null) job.run(axis);
        for (threads) |t| if (t) |th| th.join();
        var best: ?struct { axis: usize, ab: AxisBest } = null;
        for (job.result, 0..) |r, axis| {
            const ab = r orelse continue;
            const take = if (best) |b| cmpRatio(ab.num, ab.den, b.ab.num, b.ab.den) == .gt else true;
            if (take) best = .{ .axis = axis, .ab = ab };
        }
        const b = best orelse return null;
        const red = splitReduction(b.ab.num, b.ab.den, total.termNum(), total.n) orelse return null;
        @memcpy(items, scratch[b.axis][0..items.len]);
        return .{ .axis = b.axis, .pos = b.ab.pos, .red_num = red[0], .red_den = red[1] };
    }

    fn centroid(b: *const MCBox) u32 {
        var s: [4]u64 = .{ 0, 0, 0, 0 };
        var n: u64 = 0;
        for (b.items) |e| {
            const c = unpack(e.color);
            for (0..4) |k| s[k] += @as(u64, c[k]) * e.true_count;
            n += e.true_count;
        }
        if (n == 0) return 0;
        var out: Rgba = undefined;
        for (0..4) |k| out[k] = @intCast((s[k] + n / 2) / n);
        return pack(out);
    }
};

fn medianCut(arena: Allocator, gpa: Allocator, entries: []const ColorCount, max_colors: usize) Allocator.Error![]u32 {
    var scratch: MCBox.Scratch = undefined;
    var n_scratch: usize = 0;
    defer for (scratch[0..n_scratch]) |b| gpa.free(b);
    for (&scratch) |*b| {
        b.* = try gpa.alloc(ColorCount, entries.len);
        n_scratch += 1;
    }
    var boxes: std.ArrayList(MCBox) = .empty;
    defer {
        for (boxes.items) |b| gpa.free(b.items);
        boxes.deinit(gpa);
    }
    try boxes.ensureTotalCapacity(gpa, max_colors + 1);
    boxes.appendAssumeCapacity(MCBox.init(try gpa.dupe(ColorCount, entries), &scratch));
    while (boxes.items.len < max_colors) {
        var target: ?usize = null;
        var best: ?BestSplit = null;
        var best_pmin: u32 = std.math.maxInt(u32);
        for (boxes.items, 0..) |b, i| {
            const split = b.best orelse continue;
            const take = if (best) |cur| switch (cmpRatio(split.red_num, split.red_den, cur.red_num, cur.red_den)) {
                .gt => true,
                .eq => b.pmin < best_pmin,
                .lt => false,
            } else true;
            if (take) {
                best = split;
                best_pmin = b.pmin;
                target = i;
            }
        }
        const idx = target orelse break;
        const split = best.?;
        const b = boxes.swapRemove(idx);
        defer gpa.free(b.items);
        const left = try gpa.dupe(ColorCount, b.items[0..split.pos]);
        const right = gpa.dupe(ColorCount, b.items[split.pos..]) catch |err| {
            gpa.free(left);
            return err;
        };
        boxes.appendAssumeCapacity(MCBox.init(left, &scratch));
        boxes.appendAssumeCapacity(MCBox.init(right, &scratch));
    }
    var out: std.ArrayList(u32) = .empty;
    for (boxes.items) |*b| if (b.items.len > 0) try out.append(arena, b.centroid());
    return out.items;
}

/// 128-bit division without compiler_rt: a call to `__udivti3` & co.
/// pulls compiler_rt's weak libm replacements (musl's `sinf`, `exp`...)
/// into the addon, where they win over glibc's and change the float
/// results of unrelated code (the resize kernels) by an ulp.
fn udiv(n: u128, d: u128) u128 {
    std.debug.assert(d != 0);
    if (n >> 64 == 0 and d >> 64 == 0) return @as(u64, @intCast(n)) / @as(u64, @intCast(d));
    if (n < d) return 0;
    var shift: u7 = @intCast(@clz(d) - @clz(n));
    var dd = d << shift;
    var rem = n;
    var q: u128 = 0;
    while (true) {
        if (rem >= dd) {
            rem -= dd;
            q |= @as(u128, 1) << shift;
        }
        if (shift == 0) return q;
        shift -= 1;
        dd >>= 1;
    }
}

/// Truncating signed division, `d` > 0.
fn sdiv(n: i128, d: i128) i128 {
    const q: i128 = @intCast(udiv(@abs(n), @intCast(d)));
    return if (n < 0) -q else q;
}

inline fn idivRound(n: i128, d: i128) i128 {
    return if (n >= 0) sdiv(n + @divTrunc(d, 2), d) else -sdiv(-n + @divTrunc(d, 2), d);
}

inline fn wardMergeCost(ni: u128, nj: u128, d: u128) u128 {
    return udiv(ni * nj * d, ni + nj);
}

fn labMean(sl: i128, sa: i128, sb: i128, n: i128) [3]u8 {
    return lab.toRgb8(.{ .l = @intCast(idivRound(sl, n)), .a = @intCast(idivRound(sa, n)), .b = @intCast(idivRound(sb, n)) });
}

// --- k-means -------------------------------------------------------------------------------

/// The entries of a refinement with their OkLab coordinates.
const Points = struct {
    entries: []const ColorCount,
    labs: []OkLab,
    alphas: []u8,
    shards: usize,

    fn init(arena: Allocator, entries: []const ColorCount) Allocator.Error!Points {
        const p: Points = .{
            .entries = entries,
            .labs = try arena.alloc(OkLab, entries.len),
            .alphas = try arena.alloc(u8, entries.len),
            .shards = shardCount(entries.len, par_min_entries),
        };
        const C = struct {
            fn run(pp: *const Points, _: usize, s: usize, e: usize) void {
                for (s..e) |i| {
                    pp.labs[i] = labOf(pp.entries[i].color);
                    pp.alphas[i] = alphaOf(pp.entries[i].color);
                }
            }
        };
        forShards(entries.len, p.shards, &p, C.run);
        return p;
    }
};

const KAcc = struct {
    sl: [max_palette]i128,
    sca: [max_palette]i128,
    scb: [max_palette]i128,
    sl2: [max_palette]i128,
    sca2: [max_palette]i128,
    scb2: [max_palette]i128,
    sal: [max_palette]u64,
    sal2: [max_palette]u128,
    wn: [max_palette]u64,
    sse: [max_palette]u128,
    obj: u128,

    fn clear(a: *KAcc, k: usize) void {
        inline for (.{ "sl", "sca", "scb", "sl2", "sca2", "scb2", "sal", "sal2", "wn", "sse" }) |f| @memset(@field(a, f)[0..k], 0);
        a.obj = 0;
    }

    fn add(a: *KAcc, o: *const KAcc, k: usize) void {
        for (0..k) |i| {
            inline for (.{ "sl", "sca", "scb", "sl2", "sca2", "scb2", "sal", "sal2", "wn", "sse" }) |f| @field(a, f)[i] += @field(o, f)[i];
        }
        a.obj += o.obj;
    }
};

/// One assignment pass: every point to its nearest entry (guard off),
/// with the cluster sums (`second` adds the second moments and the
/// assignments of `split_merge_refine`).
const AssignCtx = struct {
    pts: *const Points,
    soa: *const Soa,
    accs: []KAcc,
    assign: ?[]u32,
    second: bool,

    fn run(c: *const AssignCtx, shard: usize, s: usize, e: usize) void {
        const acc = &c.accs[shard];
        acc.clear(c.soa.len);
        const pts = c.pts;
        for (s..e) |ei| {
            const q = pts.labs[ei];
            const qa = pts.alphas[ei];
            const idx = c.soa.nearest(q, qa, qa > 0, 0);
            const cnt = pts.entries[ei].count;
            const wd = mul64(cnt, pdistU(q, qa, c.soa.labs[idx], c.soa.alpha[idx]));
            const ci: i128 = cnt;
            acc.sl[idx] += imul(q.l, ci);
            acc.sca[idx] += imul(q.a, ci);
            acc.scb[idx] += imul(q.b, ci);
            acc.sal[idx] += @as(u64, qa) * cnt;
            acc.wn[idx] += cnt;
            acc.sse[idx] += wd;
            acc.obj += wd;
            if (c.second) {
                acc.sl2[idx] += imul(@as(i64, q.l) * q.l, ci);
                acc.sca2[idx] += imul(@as(i64, q.a) * q.a, ci);
                acc.scb2[idx] += imul(@as(i64, q.b) * q.b, ci);
                acc.sal2[idx] += mul64(@as(u64, qa) * qa, cnt);
            }
            if (c.assign) |a| a[ei] = @intCast(idx);
        }
    }
};

const Refiner = struct {
    arena: Allocator,
    pts: Points,
    accs: []KAcc,
    total: *KAcc,
    soa: *Soa,

    fn init(arena: Allocator, entries: []const ColorCount) Allocator.Error!Refiner {
        const pts = try Points.init(arena, entries);
        return .{
            .arena = arena,
            .pts = pts,
            .accs = try arena.alloc(KAcc, pts.shards),
            .total = try arena.create(KAcc),
            .soa = try arena.create(Soa),
        };
    }

    /// Assigns every point to `palette`, leaving the sums in `total`.
    fn assign(r: *Refiner, palette: []const u32, assignments: ?[]u32, second: bool) void {
        r.soa.init(palette);
        const ctx: AssignCtx = .{ .pts = &r.pts, .soa = r.soa, .accs = r.accs, .assign = assignments, .second = second };
        forShards(r.pts.entries.len, r.pts.shards, &ctx, AssignCtx.run);
        r.total.clear(palette.len);
        for (r.accs[0..@max(1, @min(r.pts.shards, @max(r.pts.entries.len, 1)))]) |*a| r.total.add(a, palette.len);
    }

    fn objective(r: *Refiner, palette: []const u32) u128 {
        r.assign(palette, null, false);
        return r.total.obj;
    }

    /// upstream `kmeans_refine`.
    fn kmeans(r: *Refiner, palette: []u32, iters: u8) Allocator.Error!void {
        const entries = r.pts.entries;
        if (palette.len == 0 or entries.len == 0 or iters == 0) return;
        const k = palette.len;
        const best = try r.arena.dupe(u32, palette);
        var best_obj: u128 = std.math.maxInt(u128);
        const pre_pass = try r.arena.alloc(u32, k);
        var min_d2: ?[]u64 = null;
        for (0..iters) |_| {
            r.assign(palette, null, false);
            const t = r.total;
            if (t.obj <= best_obj) {
                best_obj = t.obj;
                @memcpy(best, palette);
            }
            @memcpy(pre_pass, palette);
            var n_empty: usize = 0;
            var empty: [max_palette]usize = undefined;
            for (0..k) |i| {
                if (t.wn[i] == 0) {
                    empty[n_empty] = i;
                    n_empty += 1;
                    continue;
                }
                const n = t.wn[i];
                const rgb = labMean(t.sl[i], t.sca[i], t.scb[i], n);
                palette[i] = pack(.{ rgb[0], rgb[1], rgb[2], @intCast((t.sal[i] + n / 2) / n) });
            }
            if (n_empty > 0) {
                var live: Soa = undefined;
                live.init(palette);
                const md = min_d2 orelse try r.arena.alloc(u64, entries.len);
                min_d2 = md;
                for (0..entries.len) |ej| {
                    var b: u64 = std.math.maxInt(u64);
                    for (0..k) |i| if (t.wn[i] > 0) {
                        const d = pdistU(r.pts.labs[ej], r.pts.alphas[ej], live.labs[i], alphaOf(palette[i]));
                        if (d < b) b = d;
                    };
                    md[ej] = if (b == std.math.maxInt(u64)) 0 else b;
                }
                var lcg: u64 = 0x9E3779B97F4A7C15;
                for (empty[0..n_empty]) |dead| {
                    var total: u128 = 0;
                    for (md, entries) |d, e| total += @as(u128, e.count) * d;
                    var picked: usize = 0;
                    if (total == 0) {
                        var min_key: u32 = std.math.maxInt(u32);
                        for (entries, 0..) |e, i| if (e.color < min_key) {
                            min_key = e.color;
                            picked = i;
                        };
                    } else {
                        lcg = lcg *% 6364136223846793005 +% 1442695040888963407;
                        const rnd = @as(u128, lcg) - udiv(lcg, total) * total;
                        var cum: u128 = 0;
                        for (md, 0..) |d, i| {
                            cum += @as(u128, entries[i].count) * d;
                            if (cum > rnd) {
                                picked = i;
                                break;
                            }
                        }
                    }
                    palette[dead] = entries[picked].color;
                    const pl = r.pts.labs[picked];
                    const pa = r.pts.alphas[picked];
                    for (md, 0..) |*m, ej| {
                        const nd = pdistU(pl, pa, r.pts.labs[ej], r.pts.alphas[ej]);
                        if (nd < m.*) m.* = nd;
                    }
                }
            }
            if (std.mem.eql(u32, palette, pre_pass)) break;
        }
        const obj = r.objective(palette);
        if (obj <= best_obj) @memcpy(best, palette);
        @memcpy(palette, best);
    }

    /// upstream `split_merge_refine`: splits the worst cluster along its
    /// widest channel and merges the cheapest pair (Ward), kept when the
    /// objective drops.
    fn splitMerge(r: *Refiner, palette: []u32, iters: u8) Allocator.Error!void {
        const k = palette.len;
        const rounds = @min(iters, 4);
        const entries = r.pts.entries;
        if (rounds == 0 or k < 3 or entries.len < 2) return;
        const assign_buf = try r.arena.alloc(u32, entries.len);
        const cand = try r.arena.alloc(u32, k);
        var members: std.ArrayList(usize) = .empty;
        var child_a: std.ArrayList(usize) = .empty;
        var child_b: std.ArrayList(usize) = .empty;
        for (0..rounds) |_| {
            r.assign(palette, assign_buf, true);
            const acc = r.total;
            const soa = r.soa;
            const cur_obj = acc.obj;
            var s: usize = std.math.maxInt(usize);
            var best_sse: u128 = 0;
            for (0..k) |i| if (acc.wn[i] > 0 and acc.sse[i] > best_sse) {
                best_sse = acc.sse[i];
                s = i;
            };
            if (s == std.math.maxInt(usize)) break;
            var mi: usize = std.math.maxInt(usize);
            var mj: usize = std.math.maxInt(usize);
            var best_cost: u128 = std.math.maxInt(u128);
            for (0..k) |i| {
                if (acc.wn[i] == 0 or i == s) continue;
                for (i + 1..k) |j| {
                    if (acc.wn[j] == 0 or j == s) continue;
                    const d: u128 = pdistU(soa.labs[i], soa.alpha[i], soa.labs[j], soa.alpha[j]);
                    const cost = wardMergeCost(acc.wn[i], acc.wn[j], d);
                    if (cost < best_cost) {
                        best_cost = cost;
                        mi = i;
                        mj = j;
                    }
                }
            }
            if (mi == std.math.maxInt(usize)) break;
            const ns: i128 = acc.wn[s];
            const nsu: u128 = acc.wn[s];
            const chan_sse = [4]i128{
                sdiv(acc.sl2[s] * ns - acc.sl[s] * acc.sl[s], ns),
                sdiv(acc.sca2[s] * ns - acc.sca[s] * acc.sca[s], ns),
                sdiv(acc.scb2[s] * ns - acc.scb[s] * acc.scb[s], ns),
                @as(i128, @intCast(udiv(acc.sal2[s] * nsu - @as(u128, acc.sal[s]) * acc.sal[s], nsu))) * alpha_weight_lab,
            };
            var ch: usize = 0;
            for (1..4) |c| if (chan_sse[c] > chan_sse[ch]) {
                ch = c;
            };
            const ch_sum: i128 = switch (ch) {
                0 => acc.sl[s],
                1 => acc.sca[s],
                2 => acc.scb[s],
                else => acc.sal[s],
            };
            members.clearRetainingCapacity();
            for (assign_buf, 0..) |a, ei| if (a == s) try members.append(r.arena, ei);
            if (members.items.len < 2) break;
            child_a.clearRetainingCapacity();
            child_b.clearRetainingCapacity();
            for (members.items) |ei| {
                const v: i128 = switch (ch) {
                    0 => r.pts.labs[ei].l,
                    1 => r.pts.labs[ei].a,
                    2 => r.pts.labs[ei].b,
                    else => r.pts.alphas[ei],
                };
                if (v * ns <= ch_sum) try child_a.append(r.arena, ei) else try child_b.append(r.arena, ei);
            }
            if (child_a.items.len == 0 or child_b.items.len == 0) {
                const centroid: OkLab = .{
                    .l = @intCast(idivRound(acc.sl[s], ns)),
                    .a = @intCast(idivRound(acc.sca[s], ns)),
                    .b = @intCast(idivRound(acc.scb[s], ns)),
                };
                const centroid_a: u8 = @intCast((acc.sal[s] + acc.wn[s] / 2) / acc.wn[s]);
                var worst: usize = std.math.maxInt(usize);
                var worst_d: i64 = -1;
                for (members.items) |ei| {
                    const d = pdist(r.pts.labs[ei], r.pts.alphas[ei], centroid, centroid_a);
                    if (worst == std.math.maxInt(usize) or d > worst_d or (d == worst_d and entries[ei].color < entries[worst].color)) {
                        worst = ei;
                        worst_d = d;
                    }
                }
                child_b.clearRetainingCapacity();
                try child_b.append(r.arena, worst);
                child_a.clearRetainingCapacity();
                for (members.items) |ei| if (ei != worst) try child_a.append(r.arena, ei);
            }
            const nij = acc.wn[mi] + acc.wn[mj];
            const mrgb = labMean(acc.sl[mi] + acc.sl[mj], acc.sca[mi] + acc.sca[mj], acc.scb[mi] + acc.scb[mj], nij);
            const merged = pack(.{ mrgb[0], mrgb[1], mrgb[2], @intCast((acc.sal[mi] + acc.sal[mj] + nij / 2) / nij) });
            @memcpy(cand, palette);
            cand[mi] = merged;
            cand[s] = r.centroidOf(child_a.items);
            cand[mj] = r.centroidOf(child_b.items);
            try r.kmeans(cand, 2);
            const cand_obj = r.objective(cand);
            if (cand_obj < cur_obj) @memcpy(palette, cand) else break;
        }
    }

    fn centroidOf(r: *const Refiner, members: []const usize) u32 {
        var sl: i128 = 0;
        var sca: i128 = 0;
        var scb: i128 = 0;
        var sal: u64 = 0;
        var n: u64 = 0;
        for (members) |ei| {
            const c = r.pts.entries[ei].count;
            const ci: i128 = c;
            sl += imul(r.pts.labs[ei].l, ci);
            sca += imul(r.pts.labs[ei].a, ci);
            scb += imul(r.pts.labs[ei].b, ci);
            sal += @as(u64, r.pts.alphas[ei]) * c;
            n += c;
        }
        const rgb = labMean(sl, sca, scb, n);
        return pack(.{ rgb[0], rgb[1], rgb[2], @intCast((sal + n / 2) / n) });
    }
};

// --- remapping --------------------------------------------------------------------------------

const RemapCtx = struct {
    keys: []const u32,
    soa: *const Soa,
    out: []u8,

    fn run(c: *const RemapCtx, _: usize, s: usize, e: usize) void {
        for (s..e) |i| {
            const k = c.keys[i];
            const a = alphaOf(k);
            c.out[i] = @intCast(c.soa.nearest(labOf(k), a, a > 0, a));
        }
    }
};

/// upstream `remap_nearest`, computed once per distinct color.
fn remapNearest(arena: Allocator, hist: *const Histogram, palette: []const u32, indices: []u8) Allocator.Error!void {
    const soa = try arena.create(Soa);
    soa.init(palette);
    const per_key = try arena.alloc(u8, hist.keys.items.len);
    const ctx: RemapCtx = .{ .keys = hist.keys.items, .soa = soa, .out = per_key };
    forShards(per_key.len, shardCount(per_key.len, par_min_entries), &ctx, RemapCtx.run);
    for (indices, hist.pixel_slots) |*o, s| o.* = per_key[s];
}

const dither_resid_hi: f32 = 128.0;
const dither_edge_floor: f32 = 0.2;
const dither_err_deadzone: f32 = 2.0;
const dither_err_clamp: f32 = 192.0;

inline fn ditherStrength(resid: f32, activity: f32) f32 {
    // (simd.clampF: no fminf / fmaxf calls on WebAssembly.)
    const ramp = simd.clampF((resid - 0.0) / (dither_resid_hi - 0.0), 0.0, 1.0);
    const t = simd.clampF(activity / dither_edge_act, 0.0, 1.0);
    const edge = 1.0 - (1.0 - dither_edge_floor) * t;
    return simd.clampF(ramp * edge * 1.0, 0.0, 1.0);
}

const ostromoukhov_raw = [128][3]u16{
    .{ 13, 0, 5 },         .{ 13, 0, 5 },         .{ 21, 0, 10 },        .{ 7, 0, 4 },
    .{ 8, 0, 5 },          .{ 47, 3, 28 },        .{ 23, 3, 13 },        .{ 15, 3, 8 },
    .{ 22, 6, 11 },        .{ 43, 15, 20 },       .{ 7, 3, 3 },          .{ 501, 224, 211 },
    .{ 249, 116, 103 },    .{ 165, 80, 67 },      .{ 123, 62, 49 },      .{ 489, 256, 191 },
    .{ 81, 44, 31 },       .{ 483, 272, 181 },    .{ 60, 35, 22 },       .{ 53, 32, 19 },
    .{ 237, 148, 83 },     .{ 471, 304, 161 },    .{ 3, 2, 1 },          .{ 481, 314, 185 },
    .{ 354, 226, 155 },    .{ 1389, 866, 685 },   .{ 227, 138, 125 },    .{ 267, 158, 163 },
    .{ 327, 188, 220 },    .{ 61, 34, 45 },       .{ 627, 338, 505 },    .{ 1227, 638, 1075 },
    .{ 20, 10, 19 },       .{ 1937, 1000, 1767 }, .{ 977, 520, 855 },    .{ 657, 360, 551 },
    .{ 71, 40, 57 },       .{ 2005, 1160, 1539 }, .{ 337, 200, 247 },    .{ 2039, 1240, 1425 },
    .{ 257, 160, 171 },    .{ 691, 440, 437 },    .{ 1045, 680, 627 },   .{ 301, 200, 171 },
    .{ 177, 120, 95 },     .{ 2141, 1480, 1083 }, .{ 1079, 760, 513 },   .{ 725, 520, 323 },
    .{ 137, 100, 57 },     .{ 2209, 1640, 855 },  .{ 53, 40, 19 },       .{ 2243, 1720, 741 },
    .{ 565, 440, 171 },    .{ 759, 600, 209 },    .{ 1147, 920, 285 },   .{ 2311, 1880, 513 },
    .{ 97, 80, 19 },       .{ 335, 280, 57 },     .{ 1181, 1000, 171 },  .{ 793, 680, 95 },
    .{ 599, 520, 57 },     .{ 2413, 2120, 171 },  .{ 405, 360, 19 },     .{ 2447, 2200, 57 },
    .{ 11, 10, 0 },        .{ 158, 151, 3 },      .{ 178, 179, 7 },      .{ 1030, 1091, 63 },
    .{ 248, 277, 21 },     .{ 318, 375, 35 },     .{ 458, 571, 63 },     .{ 878, 1159, 147 },
    .{ 5, 7, 1 },          .{ 172, 181, 37 },     .{ 97, 76, 22 },       .{ 72, 41, 17 },
    .{ 119, 47, 29 },      .{ 4, 1, 1 },          .{ 4, 1, 1 },          .{ 4, 1, 1 },
    .{ 4, 1, 1 },          .{ 4, 1, 1 },          .{ 4, 1, 1 },          .{ 4, 1, 1 },
    .{ 4, 1, 1 },          .{ 4, 1, 1 },          .{ 65, 18, 17 },       .{ 95, 29, 26 },
    .{ 185, 62, 53 },      .{ 30, 11, 9 },        .{ 35, 14, 11 },       .{ 85, 37, 28 },
    .{ 55, 26, 19 },       .{ 80, 41, 29 },       .{ 155, 86, 59 },      .{ 5, 3, 2 },
    .{ 5, 3, 2 },          .{ 5, 3, 2 },          .{ 5, 3, 2 },          .{ 5, 3, 2 },
    .{ 5, 3, 2 },          .{ 5, 3, 2 },          .{ 5, 3, 2 },          .{ 5, 3, 2 },
    .{ 5, 3, 2 },          .{ 5, 3, 2 },          .{ 5, 3, 2 },          .{ 5, 3, 2 },
    .{ 305, 176, 119 },    .{ 155, 86, 59 },      .{ 105, 56, 39 },      .{ 80, 41, 29 },
    .{ 65, 32, 23 },       .{ 55, 26, 19 },       .{ 335, 152, 113 },    .{ 85, 37, 28 },
    .{ 115, 48, 37 },      .{ 35, 14, 11 },       .{ 355, 136, 109 },    .{ 30, 11, 9 },
    .{ 365, 128, 107 },    .{ 185, 62, 53 },      .{ 25, 8, 7 },         .{ 95, 29, 26 },
    .{ 385, 112, 103 },    .{ 65, 18, 17 },       .{ 395, 104, 101 },    .{ 4, 1, 1 },
};

const ostromoukhov: [256][3]f32 = blk: {
    var out: [256][3]f32 = undefined;
    for (0..256) |i| {
        const r = ostromoukhov_raw[if (i < 128) i else 255 - i];
        const a: f32 = @floatFromInt(r[0]);
        const b: f32 = @floatFromInt(r[1]);
        const c: f32 = @floatFromInt(r[2]);
        const m = a + b + c;
        out[i] = .{ a / m, b / m, c / m };
    }
    break :blk out;
};

inline fn diffuse(row: [][4]f32, x: isize, factor: f32, err: [4]f32) void {
    if (x < 0 or x >= row.len) return;
    const cell = &row[@intCast(x)];
    for (0..4) |k| cell[k] += err[k] * factor;
}

inline fn isZero(e: [4]f32) bool {
    return e[0] == 0.0 and e[1] == 0.0 and e[2] == 0.0 and e[3] == 0.0;
}

/// upstream `remap_dither`: serpentine Ostromoukhov error diffusion in
/// linear light, scaled down at edges and for small residuals.
fn remapDither(arena: Allocator, px: []const Rgba, width: usize, height: usize, palette: []const u32, bits: u8, indices: []u8) Allocator.Error!void {
    @memset(indices, 0);
    if (width == 0 or height == 0) return;
    const soa = try arena.create(Soa);
    soa.init(palette);
    const palette_lin = try arena.alloc([3]f32, palette.len);
    for (palette, palette_lin) |k, *l| {
        const c = unpack(k);
        l.* = .{ lab.srgbToLinear(c[0]), lab.srgbToLinear(c[1]), lab.srgbToLinear(c[2]) };
    }
    var cur = try arena.alloc([4]f32, width);
    var next = try arena.alloc([4]f32, width);
    @memset(cur, .{ 0, 0, 0, 0 });
    var memo_src: Rgba = .{ 0, 0, 0, 0 };
    var memo_want: Rgba = .{ 0, 0, 0, 0 };
    var memo_want_lin: [3]f32 = .{ 0, 0, 0 };
    var memo_idx: usize = 0;
    for (0..height) |y| {
        @memset(next, .{ 0, 0, 0, 0 });
        const l2r = y % 2 == 0;
        for (0..width) |step| {
            const x = if (l2r) step else width - 1 - step;
            const base = y * width + x;
            if (px[base][3] == 0) continue;
            const src = posterize(px[base], bits);
            const e = cur[x];
            var want: Rgba = undefined;
            var want_lin: [3]f32 = undefined;
            var idx: usize = undefined;
            if (isZero(e) and std.mem.eql(u8, &src, &memo_src)) {
                want = memo_want;
                want_lin = memo_want_lin;
                idx = memo_idx;
            } else {
                for (0..3) |k| want_lin[k] = simd.clampF(lab.srgbToLinear(src[k]) + e[k], 0.0, 1.0);
                want = .{
                    lab.linearToSrgb8(want_lin[0]),
                    lab.linearToSrgb8(want_lin[1]),
                    lab.linearToSrgb8(want_lin[2]),
                    clampU8(@as(f32, @floatFromInt(src[3])) + simd.clampF(e[3], -dither_err_clamp, dither_err_clamp)),
                };
                idx = soa.nearest(lab.fromRgb(want[0], want[1], want[2]), want[3], true, px[base][3]);
                if (isZero(e)) {
                    memo_src = src;
                    memo_want = want;
                    memo_want_lin = want_lin;
                    memo_idx = idx;
                }
            }
            indices[base] = @intCast(idx);
            const chosen = unpack(palette[idx]);
            const resid: f32 = @floatFromInt(dist2(want, chosen));
            if (resid > 0.0) {
                const activity: f32 = @floatFromInt(sourceActivity(px, width, height, x, y, src, bits));
                const strength = ditherStrength(resid, activity);
                const chosen_lin = palette_lin[idx];
                const vis = @as(f32, @floatFromInt(src[3])) / 255.0;
                const da = @as(f32, @floatFromInt(want[3])) - @as(f32, @floatFromInt(chosen[3]));
                const err = [4]f32{
                    (want_lin[0] - chosen_lin[0]) * strength * vis,
                    (want_lin[1] - chosen_lin[1]) * strength * vis,
                    (want_lin[2] - chosen_lin[2]) * strength * vis,
                    (if (@abs(da) < dither_err_deadzone) 0.0 else da) * strength,
                };
                if (!isZero(err)) {
                    const fwd: isize = if (l2r) 1 else -1;
                    const luma = (@as(u32, want[0]) * 77 + @as(u32, want[1]) * 151 + @as(u32, want[2]) * 28) >> 8;
                    const w = ostromoukhov[luma];
                    const xi: isize = @intCast(x);
                    diffuse(cur, xi + fwd, w[0], err);
                    diffuse(next, xi + fwd, w[1], err);
                    diffuse(next, xi, w[2], err);
                }
            }
        }
        std.mem.swap([][4]f32, &cur, &next);
    }
}

inline fn clampU8(v: f32) u8 {
    return @intFromFloat(simd.clampF(simd.round(v), 0.0, 255.0));
}

// --- quality ------------------------------------------------------------------------------------

const QualityPart = struct { sum: u64, n: u64, lossless: bool };

const QualityCtx = struct {
    entries: []const ColorCount,
    palette: []const u32,
    soa: *const Soa,
    parts: *[max_shards]QualityPart,

    fn run(c: *const QualityCtx, shard: usize, s: usize, e: usize) void {
        var sum: u64 = 0;
        var n: u64 = 0;
        var lossless = true;
        for (c.entries[s..e]) |entry| {
            const q = labOf(entry.color);
            const a = alphaOf(entry.color);
            const idx = c.soa.nearest(q, a, a > 0, a);
            if (c.palette[idx] != entry.color) lossless = false;
            const d = pdistU(q, a, c.soa.labs[idx], c.soa.alpha[idx]);
            sum +|= entry.count *| d;
            n += entry.count;
        }
        c.parts[shard] = .{ .sum = sum, .n = n, .lossless = lossless };
    }
};

/// 100 for an exact palette; otherwise 100 / (1 + rmse / 2048) capped at
/// 99, the rmse over the histogram in OkLab units.
fn qualityScore(arena: Allocator, entries: []const ColorCount, palette: []const u32) Allocator.Error!u8 {
    const soa = try arena.create(Soa);
    soa.init(palette);
    var parts: [max_shards]QualityPart = undefined;
    const shards = shardCount(entries.len, par_min_entries);
    const ctx: QualityCtx = .{ .entries = entries, .palette = palette, .soa = soa, .parts = &parts };
    forShards(entries.len, shards, &ctx, QualityCtx.run);
    var sum: u64 = 0;
    var n: u64 = 0;
    var lossless = true;
    for (parts[0..@max(1, @min(shards, @max(entries.len, 1)))]) |p| {
        sum +|= p.sum;
        n += p.n;
        lossless = lossless and p.lossless;
    }
    if (n == 0) return 100;
    const mse = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(n));
    if (mse <= 0.0 and lossless) return 100;
    const score = @min(100.0 / (1.0 + @sqrt(mse) / 2048.0), 99.0);
    return @intFromFloat(simd.clampF(simd.round(score), 0.0, 99.0));
}

// --- passes ---------------------------------------------------------------------------------------

const PassInput = struct {
    px: []const Rgba,
    width: usize,
    height: usize,
    has_transparent: bool,
    bits: u8,
    hist: *const Histogram,
    /// The histogram's visible colors and counts, by packed color.
    entries: []ColorCount,
    /// The same colors weighted by importance.
    cluster: []ColorCount,
    /// `cluster` with the total capped at 2^26 (median cut only).
    split_entries: ?[]ColorCount,
};

const Pass = struct {
    palette: []u32,
    indices: []u8,
    quality: u8,
};

fn quantizePass(arena: Allocator, gpa: Allocator, input: *const PassInput, max_colors0: usize, kmeans_iters: u8, dither: bool) Allocator.Error!Pass {
    const max_colors = if (input.has_transparent) @max(max_colors0, 2) else max_colors0;
    const reserve = input.has_transparent;
    const cut_colors = if (reserve) max_colors - 1 else max_colors;
    var palette: std.ArrayList(u32) = .empty;
    try palette.appendSlice(arena, try medianCut(arena, gpa, input.split_entries orelse input.cluster, @max(cut_colors, 1)));
    var refiner = try Refiner.init(arena, input.cluster);
    try refiner.kmeans(palette.items, kmeans_iters);
    try refiner.splitMerge(palette.items, kmeans_iters);
    if (reserve) {
        var any = false;
        for (palette.items) |c| if (alphaOf(c) == 0) {
            any = true;
        };
        if (!any) {
            if (palette.items.len >= max_palette) _ = palette.pop();
            try palette.insert(arena, 0, 0);
        }
    }
    std.mem.sort(u32, palette.items, {}, std.sort.asc(u32));
    // dedup
    var n: usize = 0;
    for (palette.items) |c| {
        if (n > 0 and palette.items[n - 1] == c) continue;
        palette.items[n] = c;
        n += 1;
    }
    palette.items.len = n;
    if (n == 0) try palette.append(arena, 0);
    return finishPass(arena, input, palette.items, dither);
}

fn finishPass(arena: Allocator, input: *const PassInput, palette: []u32, dither: bool) Allocator.Error!Pass {
    const indices = try arena.alloc(u8, input.px.len);
    if (dither) {
        try remapDither(arena, input.px, input.width, input.height, palette, input.bits, indices);
    } else {
        try remapNearest(arena, input.hist, palette, indices);
    }
    if (firstTransparent(palette)) |t| {
        for (input.px, indices) |p, *o| if (p[3] == 0) {
            o.* = @intCast(t);
        };
    }
    const sorted = try canonicalize(arena, palette, indices);
    const qq = try qualityScore(arena, input.entries, sorted);
    return .{ .palette = sorted, .indices = indices, .quality = qq };
}

fn firstTransparent(palette: []const u32) ?usize {
    for (palette, 0..) |c, i| if (alphaOf(c) == 0) return i;
    return null;
}

/// Sorts the palette by (a, r, g, b) (stable) and renumbers the indices.
fn canonicalize(arena: Allocator, palette: []const u32, indices: []u8) Allocator.Error![]u32 {
    const order = try arena.alloc(u8, palette.len);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    const Ctx = struct {
        pal: []const u32,
        fn less(c: @This(), a: u8, b: u8) bool {
            return alphaFirstKey(c.pal[a]) < alphaFirstKey(c.pal[b]);
        }
    };
    std.mem.sort(u8, order, Ctx{ .pal = palette }, Ctx.less);
    var remap: [max_palette]u8 = undefined;
    const sorted = try arena.alloc(u32, palette.len);
    for (order, 0..) |old, new| {
        remap[old] = @intCast(new);
        sorted[new] = palette[old];
    }
    for (indices) |*i| i.* = remap[i.*];
    return sorted;
}

/// upstream `merge_down`: merges the cheapest pair of visible entries
/// while the quality stays at least `min_quality + 2`.
fn mergeDown(arena: Allocator, input: *const PassInput, out: Pass, cfg: Config) Allocator.Error!Pass {
    var palette: []u32 = try arena.dupe(u32, out.palette);
    var merged_any = false;
    const soa = try arena.create(Soa);
    for (0..8) |_| {
        var cand_idx: std.ArrayList(usize) = .empty;
        for (palette, 0..) |c, i| if (alphaOf(c) > 0) try cand_idx.append(arena, i);
        if (cand_idx.items.len < 2) break;
        soa.init(palette);
        const n = palette.len;
        const w = try arena.alloc(u64, n);
        const sl = try arena.alloc(i128, n);
        const sca = try arena.alloc(i128, n);
        const scb = try arena.alloc(i128, n);
        const sa = try arena.alloc(u64, n);
        for ([_][]u64{ w, sa }) |arr| @memset(arr, 0);
        for ([_][]i128{ sl, sca, scb }) |arr| @memset(arr, 0);
        for (input.entries) |e| {
            const q = labOf(e.color);
            const a = alphaOf(e.color);
            const idx = soa.nearest(q, a, a > 0, 0);
            const c: i128 = e.count;
            w[idx] += e.count;
            sl[idx] += imul(q.l, c);
            sca[idx] += imul(q.a, c);
            scb[idx] += imul(q.b, c);
            sa[idx] += @as(u64, a) * e.count;
        }
        var best: ?struct { cost: u128, i: usize, j: usize } = null;
        for (cand_idx.items, 0..) |i, ii| {
            for (cand_idx.items[ii + 1 ..]) |j| {
                const d: u128 = pdistU(soa.labs[i], alphaOf(palette[i]), soa.labs[j], alphaOf(palette[j]));
                const wi: u128 = w[i];
                const wj: u128 = w[j];
                const cost = if (wi + wj == 0) 0 else wardMergeCost(wi, wj, d);
                if (best == null or cost < best.?.cost) best = .{ .cost = cost, .i = i, .j = j };
            }
        }
        const b = best orelse break;
        const wsum = w[b.i] + w[b.j];
        const merged = if (wsum == 0) palette[b.i] else blk: {
            const rgb = labMean(sl[b.i] + sl[b.j], sca[b.i] + sca[b.j], scb[b.i] + scb[b.j], wsum);
            break :blk pack(.{ rgb[0], rgb[1], rgb[2], @intCast((sa[b.i] + sa[b.j] + wsum / 2) / wsum) });
        };
        const cand = try arena.alloc(u32, n - 1);
        @memcpy(cand[0..b.j], palette[0..b.j]);
        @memcpy(cand[b.j..], palette[b.j + 1 ..]);
        cand[b.i] = merged;
        const q = try qualityScore(arena, input.entries, cand);
        if (@as(u32, q) < @as(u32, cfg.min_quality) + 2) break;
        palette = cand;
        merged_any = true;
    }
    if (!merged_any) return out;
    return finishPass(arena, input, palette, cfg.dither);
}

/// The arguments and results of the dispatched quantizer
/// (`simd.Kernels.quantize`); the output is malloc'd.
pub const QuantizeArgs = extern struct {
    px: [*]const Rgba,
    width: usize,
    height: usize,
    max_colors: u16,
    min_quality: u8,
    kmeans_iters: u8,
    dither: bool,
    posterization: u8,
    merge_down: bool,
    ok: bool = false,
    quality: u8 = 0,
    palette: [*]Rgba = undefined,
    palette_len: usize = 0,
    indices: [*]u8 = undefined,
};

/// The quantizer (`simd.Kernels.quantize`): all of it is compiled per CPU
/// level, as its searches and sums are spread over the whole pass.
pub fn quantizeC(a: *QuantizeArgs) callconv(.c) void {
    const cfg: Config = .{ .max_colors = a.max_colors, .min_quality = a.min_quality, .kmeans_iters = a.kmeans_iters, .dither = a.dither, .posterization = a.posterization, .merge_down = a.merge_down };
    const out = quantizeImpl(malloc, a.px[0 .. a.width * a.height], a.width, a.height, cfg) catch return;
    a.ok = true;
    a.quality = out.quality;
    a.palette = out.palette.ptr;
    a.palette_len = out.palette.len;
    a.indices = out.indices.ptr;
}

const malloc = @import("codecs.zig").malloc_allocator;

/// upstream `quantize_rgba`. The output is `gpa`-owned. With the malloc
/// allocator (the addon's), the kernels of the CPU's level run it.
pub fn quantize(gpa: Allocator, px: []const Rgba, width: usize, height: usize, cfg: Config) Allocator.Error!Output {
    if (gpa.vtable != malloc.vtable) return quantizeImpl(gpa, px, width, height, cfg);
    return quantizeWith(simd.get(), px, width, height, cfg);
}

fn quantizeWith(k: *const simd.Kernels, px: []const Rgba, width: usize, height: usize, cfg: Config) Allocator.Error!Output {
    std.debug.assert(px.len == width * height);
    var a: QuantizeArgs = .{ .px = px.ptr, .width = width, .height = height, .max_colors = cfg.max_colors, .min_quality = cfg.min_quality, .kmeans_iters = cfg.kmeans_iters, .dither = cfg.dither, .posterization = cfg.posterization, .merge_down = cfg.merge_down };
    k.quantize(&a);
    if (!a.ok) return error.OutOfMemory;
    return .{ .palette = a.palette[0..a.palette_len], .indices = a.indices[0..px.len], .quality = a.quality };
}

fn quantizeImpl(gpa: Allocator, px: []const Rgba, width: usize, height: usize, cfg: Config) Allocator.Error!Output {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bits = @min(cfg.posterization, 7);
    const hist = try Histogram.build(arena, px, bits);
    const keys = hist.keys.items;
    const max_colors: usize = std.math.clamp(cfg.max_colors, 1, max_palette);
    if (keys.len <= max_colors) {
        const palette = try gpa.alloc(Rgba, keys.len);
        errdefer gpa.free(palette);
        const order = try arena.alloc(u32, keys.len);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        const Ctx = struct {
            keys: []const u32,
            fn less(c: @This(), a: u32, b: u32) bool {
                return alphaFirstKey(c.keys[a]) < alphaFirstKey(c.keys[b]);
            }
        };
        std.mem.sort(u32, order, Ctx{ .keys = keys }, Ctx.less);
        const lut = try arena.alloc(u8, keys.len);
        for (order, 0..) |slot, i| {
            lut[slot] = @intCast(i);
            palette[i] = unpack(keys[slot]);
        }
        const indices = try gpa.alloc(u8, px.len);
        for (indices, hist.pixel_slots) |*o, s| o.* = lut[s];
        return .{ .palette = palette, .indices = indices, .quality = 100 };
    }

    var has_transparent = false;
    var n_visible: usize = 0;
    for (keys) |k| {
        if (alphaOf(k) == 0) has_transparent = true else n_visible += 1;
    }
    // Importance: flat areas weigh 256 per pixel, edges down to 32.
    const weights = try arena.alloc(u16, px.len);
    const ictx: ImportanceCtx = .{ .px = px, .width = width, .height = height, .bits = bits, .weights = weights };
    forShards(px.len, shardCount(px.len, par_min_pixels), &ictx, ImportanceCtx.run);
    const importance = try arena.alloc(u64, keys.len);
    @memset(importance, 0);
    for (hist.pixel_slots, weights) |s, w| importance[s] += w;

    const entries = try arena.alloc(ColorCount, n_visible);
    const cluster = try arena.alloc(ColorCount, n_visible);
    {
        var i: usize = 0;
        for (keys, 0..) |k, s| if (alphaOf(k) != 0) {
            entries[i] = .{ .color = k, .count = hist.counts.items[s], .true_count = hist.counts.items[s] };
            cluster[i] = .{ .color = k, .count = @max(importance[s] / @as(u64, importance_full), 1), .true_count = 0 };
            i += 1;
        };
        const Ctx = struct {
            fn less(_: void, a: ColorCount, b: ColorCount) bool {
                return a.color < b.color;
            }
        };
        std.mem.sortUnstable(ColorCount, entries, {}, Ctx.less);
        std.mem.sortUnstable(ColorCount, cluster, {}, Ctx.less);
        for (cluster) |*c| c.true_count = c.count;
    }
    const cap: u128 = 1 << 26;
    var cluster_total: u128 = 0;
    for (cluster) |c| cluster_total += c.count;
    var split_entries: ?[]ColorCount = null;
    if (cluster_total > cap) {
        const capped = try arena.dupe(ColorCount, cluster);
        for (capped) |*e| e.count = @intCast(@max(udiv(@as(u128, e.count) * cap, cluster_total), 1));
        split_entries = capped;
    }
    const input: PassInput = .{
        .px = px,
        .width = width,
        .height = height,
        .has_transparent = has_transparent,
        .bits = bits,
        .hist = &hist,
        .entries = entries,
        .cluster = cluster,
        .split_entries = split_entries,
    };
    var result = try quantizePass(arena, gpa, &input, max_colors, cfg.kmeans_iters, cfg.dither);
    if (result.quality < cfg.min_quality and max_colors < max_palette) {
        const retry = try quantizePass(arena, gpa, &input, max_palette, cfg.kmeans_iters +| 1, cfg.dither);
        if (retry.quality >= result.quality) return toOutput(gpa, retry);
    }
    if (cfg.merge_down and result.quality >= cfg.min_quality) result = try mergeDown(arena, &input, result, cfg);
    return toOutput(gpa, result);
}

fn toOutput(gpa: Allocator, p: Pass) Allocator.Error!Output {
    const palette = try gpa.alloc(Rgba, p.palette.len);
    errdefer gpa.free(palette);
    for (palette, p.palette) |*o, k| o.* = unpack(k);
    return .{ .palette = palette, .indices = try gpa.dupe(u8, p.indices), .quality = p.quality };
}

// --- tests ------------------------------------------------------------------------------------------

const testing = std.testing;

fn testPixels(alloc: Allocator, w: usize, h: usize, alpha: bool) ![]Rgba {
    const px = try alloc.alloc(Rgba, w * h);
    for (0..h) |y| for (0..w) |x| {
        px[y * w + x] = .{
            @intCast(x * 255 / w),
            @intCast(y * 255 / h),
            @intCast((x + y) * 255 / (w + h)),
            if (alpha) @intCast((x * 7 + y * 3) % 256) else 255,
        };
    };
    return px;
}

test "quantize: 128-bit division" {
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    for (0..10000) |i| {
        const n: u128 = rnd.int(u128) >> @intCast(rnd.uintLessThan(u8, 128));
        var d: u128 = rnd.int(u128) >> @intCast(rnd.uintLessThan(u8, 128));
        if (d == 0) d = 1;
        try testing.expectEqual(n / d, udiv(n, d));
        const sn: i128 = if (i % 2 == 0) @intCast(n >> 1) else -@as(i128, @intCast(n >> 1));
        const sd: i128 = @intCast(@max(d >> 1, 1));
        try testing.expectEqual(@divTrunc(sn, sd), sdiv(sn, sd));
    }
}

test "quantize: widening multiply and ratio comparison" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..2000) |i| {
        const a: u128 = if (i % 3 == 0) std.math.maxInt(u128) - @as(u128, r.int(u16)) else r.int(u128) >> r.uintLessThan(u7, 127);
        const b: u128 = r.int(u128) >> r.uintLessThan(u7, 127);
        const w = mulWide(a, b);
        const p: u256 = @as(u256, a) * b;
        try std.testing.expectEqual(@as(u128, @truncate(p >> 128)), w[0]);
        try std.testing.expectEqual(@as(u128, @truncate(p)), w[1]);
    }
    try std.testing.expectEqual(std.math.Order.lt, cmpRatio(1, 3, 1, 2));
    try std.testing.expectEqual(std.math.Order.gt, cmpRatio(-1, 3, -1, 2));
    try std.testing.expectEqual(std.math.Order.eq, cmpRatio(2, 4, 1, 2));
    try std.testing.expectEqual(std.math.Order.lt, cmpRatio(-5, 1, 0, 9));
    const big: i128 = std.math.maxInt(i128);
    try std.testing.expectEqual(std.math.Order.gt, cmpRatio(big, big - 1, big - 1, big));
}

test "quantize: few colors are kept exactly" {
    const gpa = testing.allocator;
    var px: [64]Rgba = undefined;
    for (&px, 0..) |*p, i| p.* = if (i % 3 == 0) .{ 10, 20, 30, 255 } else if (i % 3 == 1) .{ 200, 0, 0, 128 } else .{ 5, 5, 5, 0 };
    var out = try quantize(gpa, &px, 8, 8, .{});
    defer out.deinit(gpa);
    try testing.expectEqual(@as(u8, 100), out.quality);
    try testing.expectEqual(@as(usize, 3), out.palette.len);
    // (a, r, g, b) order; transparent pixels collapse to 0,0,0,0.
    try testing.expectEqual(Rgba{ 0, 0, 0, 0 }, out.palette[0]);
    try testing.expectEqual(Rgba{ 200, 0, 0, 128 }, out.palette[1]);
    for (px, out.indices) |p, i| {
        if (p[3] != 0) try testing.expectEqual(p, out.palette[i]);
    }
}

test "quantize: gradient within the palette size and quality bounds" {
    const gpa = testing.allocator;
    inline for (.{ false, true }) |alpha| {
        const px = try testPixels(gpa, 97, 61, alpha);
        defer gpa.free(px);
        for ([_]Config{ .{}, .{ .max_colors = 16, .dither = false }, .{ .max_colors = 2, .kmeans_iters = 0 }, .{ .max_colors = 1 }, .{ .max_colors = 64, .merge_down = true, .min_quality = 50 }, .{ .posterization = 3 } }) |cfg| {
            var out = try quantize(gpa, px, 97, 61, cfg);
            defer out.deinit(gpa);
            try testing.expect(out.palette.len >= 1 and out.palette.len <= 256);
            try testing.expect(out.quality <= 100);
            for (out.indices) |i| try testing.expect(i < out.palette.len);
            for (px, out.indices) |p, i| if (p[3] == 0) try testing.expectEqual(@as(u8, 0), out.palette[i][3]);
        }
    }
}

test "quantize: kernels match the scalar scan" {
    var prng = std.Random.DefaultPrng.init(42);
    const rnd = prng.random();
    var soa: Soa = undefined;
    for (0..200) |_| {
        const n = rnd.intRangeAtMost(usize, 1, 256);
        var pal: [256]u32 = undefined;
        const opaque_pal = rnd.boolean();
        for (pal[0..n]) |*p| {
            p.* = rnd.int(u32);
            if (opaque_pal) p.* |= 0xff;
            if (rnd.intRangeLessThan(u8, 0, 8) == 0) p.* = pal[0];
        }
        soa.init(pal[0..n]);
        for (0..50) |_| {
            const qc = rnd.int(u32) | if (rnd.boolean()) @as(u32, 0xff) else 0;
            const q = labOf(qc);
            const qa = alphaOf(qc);
            const skip = rnd.boolean();
            const guard = if (rnd.boolean()) qa else 0;
            // Scalar reference (upstream `nearest_oklab`).
            var best: usize = std.math.maxInt(usize);
            var best_d: i64 = std.math.maxInt(i64);
            for (0..2) |pass| {
                for (0..n) |i| {
                    const pa = soa.alpha[i];
                    if (pass == 0 and skip and pa == 0) continue;
                    var d = pdist(q, qa, soa.labs[i], pa);
                    if (guard > pa) {
                        const drop: i64 = @as(i64, guard) - pa;
                        d += 8000 * drop * drop + 7 * drop * drop * drop;
                    }
                    if (d < best_d) {
                        best_d = d;
                        best = i;
                    }
                }
                if (best != std.math.maxInt(usize)) break;
            }
            if (soa.all_opaque and qa == 255) {
                best = 0;
                best_d = std.math.maxInt(i64);
                for (0..n) |i| {
                    const d = lab.distSq(q, soa.labs[i]);
                    if (d < best_d) {
                        best_d = d;
                        best = i;
                    }
                }
            }
            try testing.expectEqual(best, soa.nearest(q, qa, skip, guard));
        }
    }
}

test "quantize: every CPU level gives the same output" {
    const px = try testPixels(malloc, 131, 77, true);
    defer malloc.free(px);
    var buf: [3]*const simd.Kernels = undefined;
    const tables = simd.available(&buf);
    for ([_]bool{ true, false }) |dither| {
        const cfg: Config = .{ .max_colors = 40, .dither = dither, .min_quality = 0 };
        var ref = try quantizeImpl(malloc, px, 131, 77, cfg);
        defer ref.deinit(malloc);
        for (tables) |t| {
            var out = try quantizeWith(t, px, 131, 77, cfg);
            defer out.deinit(malloc);
            try testing.expectEqual(ref.quality, out.quality);
            try testing.expectEqualSlices(Rgba, ref.palette, out.palette);
            try testing.expectEqualSlices(u8, ref.indices, out.indices);
        }
    }
}
