//! Lossless PNG optimizer behind `losslessCompressPng` and the final
//! re-encode of `pngQuantize`: a port of the parts of oxipng 10.2 that
//! upstream (@napi-rs/image) uses, on the vendored libdeflate.
//!
//! The pipeline is oxipng's: parse the chunks (CRC checks unless
//! `fix_errors`), inflate and unfilter the image, strip chunks, then
//! `perform_reductions` (16 -> 8 bits, RGB -> gray, palette cleanup and
//! sorting, alpha removal, conversion to a palette, palette reordering by
//! co-occurrence, low bit depths), evaluate the candidate images with fast
//! deflate settings (filters None and Bigrams at level 8), try the remaining
//! row filters on the winner, and compress the best one with libdeflate at
//! the final level (11 by default, 12 for `pngQuantize`). Animated PNGs
//! keep their frames (recompressed) and get no reductions. The output is
//! kept only when it is smaller than the input (unless `force`).
//!
//! Candidate trials run on as many threads as there are CPUs, like oxipng's
//! rayon evaluator; the winner is chosen by the same total order, so the
//! result does not depend on the thread count.

const std = @import("std");
const codecs = @import("codecs.zig");
const deflate = codecs.deflate;
const Allocator = std.mem.Allocator;
const gpa = codecs.malloc_allocator;

pub const signature = "\x89PNG\r\n\x1a\n";

// --- options ------------------------------------------------------------------

/// oxipng `FilterStrategy`: the five basic row filters and the Bigrams
/// heuristic (the only heuristic upstream's settings reach). The values
/// give oxipng's derived `Ord`, used to break ties between candidates.
pub const Strategy = enum(u8) { none = 0, sub = 1, up = 2, average = 3, paeth = 4, bigrams = 7 };

pub const FilterSet = struct {
    mask: u8 = 0,

    pub const basic: FilterSet = .{ .mask = 0x1f };

    fn bitOf(s: Strategy) u8 {
        return if (s == .bigrams) 0x20 else @as(u8, 1) << @intCast(@intFromEnum(s));
    }

    pub fn with(self: FilterSet, s: Strategy) FilterSet {
        return .{ .mask = self.mask | bitOf(s) };
    }

    pub fn len(self: FilterSet) usize {
        return @popCount(self.mask);
    }

    fn minus(self: FilterSet, other: FilterSet) FilterSet {
        return .{ .mask = self.mask & ~other.mask };
    }

    fn list(self: FilterSet, buf: *[6]Strategy) []Strategy {
        var n: usize = 0;
        for ([_]Strategy{ .none, .sub, .up, .average, .paeth, .bigrams }) |s| {
            if (self.mask & bitOf(s) != 0) {
                buf[n] = s;
                n += 1;
            }
        }
        return buf[0..n];
    }
};

/// oxipng `StripChunks`: `None` keeps every chunk, `Safe` keeps the ones
/// that affect display (cICP, iCCP, sRGB, pHYs and the APNG chunks), `All`
/// keeps none.
pub const Strip = enum { none, safe, all };

pub const Options = struct {
    fix_errors: bool = false,
    force: bool = false,
    filters: FilterSet = FilterSet.basic,
    bit_depth_reduction: bool = true,
    color_type_reduction: bool = true,
    palette_reduction: bool = true,
    grayscale_reduction: bool = true,
    idat_recoding: bool = true,
    strip: Strip = .safe,
    /// libdeflate level of the final compression (`Deflater::Libdeflater`).
    compression: u8 = 11,
    /// `Some(false)`: de-interlace. `null` (APNG): keep as is.
    interlace: ?bool = false,
};

// --- errors ---------------------------------------------------------------------

pub const Error = error{ OptimizeFailed, OutOfMemory };

/// oxipng `PngError` messages.
const PngError = union(enum) {
    not_png,
    truncated,
    crc_mismatch: [4]u8,
    chunk_missing: []const u8,
    invalid_data,
    inflated_too_long: usize,
    apng_out_of_order,

    fn raise(e: PngError, msg: *codecs.Message) Error {
        switch (e) {
            .not_png => msg.set("Invalid header detected; Not a PNG file", .{}),
            .truncated => msg.set("Missing data in the file; the file is truncated", .{}),
            .crc_mismatch => |n| msg.set("CRC mismatch in {s} chunk; May be recoverable by using --fix", .{&n}),
            .chunk_missing => |s| msg.set("Chunk {s} missing or empty", .{s}),
            .invalid_data => msg.set("Invalid data found; unable to read PNG file", .{}),
            .inflated_too_long => |n| msg.set("Inflated data would exceed the maximum size ({d} bytes)", .{n}),
            .apng_out_of_order => msg.set("APNG chunks are out of order", .{}),
        }
        return error.OptimizeFailed;
    }
};

// --- the image ------------------------------------------------------------------

pub const Kind = enum(u8) { gray = 0, rgb = 2, indexed = 3, gray_alpha = 4, rgba = 6 };
pub const Rgba = [4]u8;

pub const ColorType = struct {
    kind: Kind,
    /// The tRNS color of gray (`[0]`, others 0) and RGB images.
    trns: ?[3]u16 = null,
    /// The palette of indexed images, alpha from tRNS.
    palette: []const Rgba = &.{},

    pub fn channels(c: ColorType) usize {
        return switch (c.kind) {
            .gray, .indexed => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }

    fn isGray(c: ColorType) bool {
        return c.kind == .gray or c.kind == .gray_alpha;
    }

    fn isRgb(c: ColorType) bool {
        return c.kind == .rgb or c.kind == .rgba;
    }

    fn hasAlpha(c: ColorType) bool {
        return c.kind == .gray_alpha or c.kind == .rgba;
    }

    fn hasTrns(c: ColorType) bool {
        return (c.kind == .gray or c.kind == .rgb) and c.trns != null;
    }

    fn eql(a: ColorType, b: ColorType) bool {
        if (a.kind != b.kind) return false;
        return switch (a.kind) {
            .gray, .rgb => std.meta.eql(a.trns, b.trns),
            .indexed => a.palette.len == b.palette.len and std.mem.eql(u8, std.mem.sliceAsBytes(a.palette), std.mem.sliceAsBytes(b.palette)),
            else => true,
        };
    }
};

/// oxipng `PngImage`: unfiltered scan lines without filter bytes (the
/// passes one after the other when interlaced).
pub const Image = struct {
    width: u32,
    height: u32,
    depth: u8,
    color: ColorType,
    interlaced: bool,
    data: []u8,

    fn bitsPerPixel(img: *const Image) usize {
        return img.depth * img.color.channels();
    }

    fn bytesPerChannel(img: *const Image) usize {
        return if (img.depth == 16) 2 else 1;
    }

    /// The filter unit, in bytes.
    fn filterBpp(img: *const Image) usize {
        return img.bytesPerChannel() * img.color.channels();
    }

    fn rawDataSize(img: *const Image) usize {
        return rawSize(img.width, img.height, img.bitsPerPixel(), img.interlaced);
    }

    fn keyChunksSize(img: *const Image) usize {
        switch (img.color.kind) {
            .indexed => {
                const pal = img.color.palette;
                const plte = 12 + pal.len * 3;
                var last: ?usize = null;
                for (pal, 0..) |p, i| if (p[3] != 255) {
                    last = i;
                };
                return if (last) |t| plte + 12 + t + 1 else plte;
            },
            .gray => return if (img.color.trns != null) 12 + 2 else 0,
            .rgb => return if (img.color.trns != null) 12 + 6 else 0,
            else => return 0,
        }
    }

    fn estimatedOutputSize(img: *const Image, idat_len: usize) usize {
        return idat_len + img.keyChunksSize();
    }

    fn lines(img: *const Image) ScanLines {
        return ScanLines.init(img.width, img.height, img.bitsPerPixel(), img.interlaced, img.data, false);
    }

    fn derive(img: *const Image, color: ColorType, depth: u8, data: []u8) Image {
        return .{ .width = img.width, .height = img.height, .depth = depth, .color = color, .interlaced = img.interlaced, .data = data };
    }
};

/// oxipng `IhdrData::raw_data_size`: the filtered size, filter bytes
/// included.
fn rawSize(width: u32, height: u32, bpp: usize, interlaced: bool) usize {
    // (In u64, saturated to usize: wasm32 has a 32-bit usize.)
    return std.math.cast(usize, rawSize64(width, height, bpp, interlaced)) orelse std.math.maxInt(usize);
}

fn rawSize64(width: u32, height: u32, bpp_: usize, interlaced: bool) u64 {
    const bpp: u64 = bpp_;
    const w: u64 = width;
    const h: u64 = height;
    const bm = struct {
        fn f(b: u64, ww: u64, hh: u64) u64 {
            return (ww * b + 7) / 8 * hh;
        }
    }.f;
    if (!interlaced) return bm(bpp, w, h) + h;
    var size = bm(bpp, (w + 7) >> 3, (h + 7) >> 3) + ((h + 7) >> 3);
    if (w > 4) size += bm(bpp, (w + 3) >> 3, (h + 7) >> 3) + ((h + 7) >> 3);
    size += bm(bpp, (w + 3) >> 2, (h + 3) >> 3) + ((h + 3) >> 3);
    if (w > 2) size += bm(bpp, (w + 1) >> 2, (h + 3) >> 2) + ((h + 3) >> 2);
    size += bm(bpp, (w + 1) >> 1, (h + 1) >> 2) + ((h + 1) >> 2);
    if (w > 1) size += bm(bpp, w >> 1, (h + 1) >> 1) + ((h + 1) >> 1);
    return size + bm(bpp, w, h >> 1) + (h >> 1);
}

const ScanLine = struct { filter: u8, data: []u8, pass: ?u8, num_pixels: usize };

/// oxipng `ScanLines`: walks the rows (and Adam7 passes) of filtered or
/// unfiltered data.
const ScanLines = struct {
    pass: ?[2]u32,
    bits_per_pixel: usize,
    width: u32,
    height: u32,
    left: usize,
    has_filter: bool,
    raw: []u8,

    fn init(width: u32, height: u32, bpp: usize, interlaced: bool, raw: []u8, has_filter: bool) ScanLines {
        return .{
            .pass = if (interlaced) .{ 1, 0 } else null,
            .bits_per_pixel = bpp,
            .width = width,
            .height = height,
            .left = raw.len,
            .has_filter = has_filter,
            .raw = raw,
        };
    }

    fn next(s: *ScanLines) ?ScanLine {
        if (s.left == 0) return null;
        var pixels_per_line: u32 = s.width;
        var current_pass: ?u8 = null;
        if (s.pass) |*pass| {
            if (s.width < 5 and pass[0] == 2) pass.* = .{ 3, 4 };
            if (s.height < 5 and pass[0] == 3) pass.* = .{ 4, 0 };
            if (s.width < 3 and pass[0] == 4) pass.* = .{ 5, 2 };
            if (s.height < 3 and pass[0] == 5) pass.* = .{ 6, 0 };
            if (s.width == 1 and pass[0] == 6) pass.* = .{ 7, 1 };
            const factor: u32, const y_steps: u32 = switch (pass[0]) {
                1, 2 => .{ 8, 8 },
                3 => .{ 4, 8 },
                4 => .{ 4, 4 },
                5 => .{ 2, 4 },
                6 => .{ 2, 2 },
                7 => .{ 1, 2 },
                else => return null,
            };
            pixels_per_line = s.width / factor;
            const gap = s.width % factor;
            switch (pass[0]) {
                1, 3, 5 => if (gap > 0) {
                    pixels_per_line += 1;
                },
                2 => if (gap >= 5) {
                    pixels_per_line += 1;
                },
                4 => if (gap >= 3) {
                    pixels_per_line += 1;
                },
                6 => if (gap >= 2) {
                    pixels_per_line += 1;
                },
                else => {},
            }
            current_pass = @intCast(pass[0]);
            if (pass[1] + y_steps >= s.height) {
                pass[0] += 1;
                pass[1] = switch (pass[0]) {
                    3 => 4,
                    5 => 2,
                    7 => 1,
                    else => 0,
                };
            } else {
                pass[1] += y_steps;
            }
        }
        var len = (@as(usize, pixels_per_line) * s.bits_per_pixel + 7) / 8;
        if (s.has_filter) len += 1;
        if (s.left < len) return null;
        s.left -= len;
        if (s.raw.len < len) return null;
        var data = s.raw[0..len];
        s.raw = s.raw[len..];
        var filter: u8 = 0;
        if (s.has_filter) {
            filter = data[0];
            data = data[1..];
        }
        return .{ .filter = filter, .data = data, .pass = current_pass, .num_pixels = pixels_per_line };
    }
};

// --- filters ----------------------------------------------------------------------

inline fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Filters one line into `out` (filter byte + `data.len` bytes).
fn filterLine(f: u8, bpp: usize, data: []const u8, prev: []const u8, out: []u8) void {
    out[0] = f;
    const o = out[1..][0..data.len];
    const n = data.len;
    const V = @Vector(16, u8);
    const W = @Vector(16, i16);
    switch (f) {
        0 => @memcpy(o, data),
        1 => {
            @memcpy(o[0..@min(bpp, n)], data[0..@min(bpp, n)]);
            var i: usize = bpp;
            while (i + 16 <= n) : (i += 16) {
                const a: V = data[i..][0..16].*;
                const b: V = data[i - bpp ..][0..16].*;
                o[i..][0..16].* = a -% b;
            }
            while (i < n) : (i += 1) o[i] = data[i] -% data[i - bpp];
        },
        2 => {
            var i: usize = 0;
            while (i + 16 <= n) : (i += 16) {
                const a: V = data[i..][0..16].*;
                const b: V = prev[i..][0..16].*;
                o[i..][0..16].* = a -% b;
            }
            while (i < n) : (i += 1) o[i] = data[i] -% prev[i];
        },
        3 => {
            const m = @min(bpp, n);
            for (0..m) |i| o[i] = data[i] -% (prev[i] >> 1);
            var i: usize = bpp;
            while (i + 16 <= n) : (i += 16) {
                const left: W = @as(V, data[i - bpp ..][0..16].*);
                const up: W = @as(V, prev[i..][0..16].*);
                const avg: V = @intCast((left + up) >> @splat(1));
                o[i..][0..16].* = @as(V, data[i..][0..16].*) -% avg;
            }
            while (i < n) : (i += 1) o[i] = data[i] -% @as(u8, @intCast((@as(u16, data[i - bpp]) + prev[i]) >> 1));
        },
        4 => {
            const m = @min(bpp, n);
            for (0..m) |i| o[i] = data[i] -% prev[i];
            var i: usize = bpp;
            while (i + 16 <= n) : (i += 16) {
                const a: W = @as(V, data[i - bpp ..][0..16].*);
                const b: W = @as(V, prev[i..][0..16].*);
                const c: W = @as(V, prev[i - bpp ..][0..16].*);
                const pa = @abs(b - c);
                const pb = @abs(a - c);
                const pc = @abs(a + b - c - c);
                const pred: W = @select(i16, (pa <= pb) & (pa <= pc), a, @select(i16, pb <= pc, b, c));
                o[i..][0..16].* = @as(V, data[i..][0..16].*) -% @as(V, @intCast(pred));
            }
            while (i < n) : (i += 1) o[i] = data[i] -% paethPredictor(data[i - bpp], prev[i], prev[i - bpp]);
        },
        else => unreachable,
    }
}

/// Undoes filter `f` of one line into `out`.
fn unfilterLine(f: u8, bpp: usize, data: []const u8, prev: []const u8, out: []u8) bool {
    const n = data.len;
    switch (f) {
        0 => @memcpy(out[0..n], data),
        1 => {
            @memcpy(out[0..@min(bpp, n)], data[0..@min(bpp, n)]);
            var i: usize = bpp;
            while (i < n) : (i += 1) out[i] = data[i] +% out[i - bpp];
        },
        2 => {
            const V = @Vector(16, u8);
            var i: usize = 0;
            while (i + 16 <= n) : (i += 16) {
                const a: V = data[i..][0..16].*;
                const b: V = prev[i..][0..16].*;
                out[i..][0..16].* = a +% b;
            }
            while (i < n) : (i += 1) out[i] = data[i] +% prev[i];
        },
        3 => {
            for (0..@min(bpp, n)) |i| out[i] = data[i] +% (prev[i] >> 1);
            var i: usize = bpp;
            while (i < n) : (i += 1) out[i] = data[i] +% @as(u8, @intCast((@as(u16, out[i - bpp]) + prev[i]) >> 1));
        },
        4 => {
            for (0..@min(bpp, n)) |i| out[i] = data[i] +% prev[i];
            var i: usize = bpp;
            while (i < n) : (i += 1) out[i] = data[i] +% paethPredictor(out[i - bpp], prev[i], prev[i - bpp]);
        },
        else => return false,
    }
    return true;
}

/// oxipng's Bigrams heuristic: the number of distinct byte pairs in the
/// filtered line (filter byte included); the lowest count wins.
const Bigrams = struct {
    seen: *[0x10000]bool,
    touched: []u16,
    n_touched: usize = 0,
    best_size: usize = std.math.maxInt(usize),

    fn evaluate(b: *Bigrams, line: []const u8) bool {
        for (b.touched[0..b.n_touched]) |idx| b.seen[idx] = false;
        b.n_touched = 0;
        var count: usize = 0;
        var i: usize = 0;
        while (i + 1 < line.len) : (i += 1) {
            const bigram = (@as(u16, line[i]) << 8) | line[i + 1];
            if (!b.seen[bigram]) {
                count += 1;
                if (count >= b.best_size) return false;
                b.seen[bigram] = true;
                b.touched[b.n_touched] = bigram;
                b.n_touched += 1;
            }
        }
        b.best_size = count;
        return true;
    }
};

/// Per-thread buffers for filtering.
const Scratch = struct {
    zeros: []u8,
    best_line: []u8,
    seen: *[0x10000]bool,
    touched: []u16,

    fn init(max_line: usize) Allocator.Error!Scratch {
        const zeros = try gpa.alloc(u8, max_line + 1);
        errdefer gpa.free(zeros);
        @memset(zeros, 0);
        const best_line = try gpa.alloc(u8, max_line + 1);
        errdefer gpa.free(best_line);
        const seen = try gpa.create([0x10000]bool);
        errdefer gpa.destroy(seen);
        @memset(seen, false);
        const touched = try gpa.alloc(u16, max_line + 2);
        return .{ .zeros = zeros, .best_line = best_line, .seen = seen, .touched = touched };
    }

    fn deinit(s: *Scratch) void {
        gpa.free(s.zeros);
        gpa.free(s.best_line);
        gpa.destroy(s.seen);
        gpa.free(s.touched);
    }
};

const FilterSpec = union(enum) {
    strategy: Strategy,
    /// One filter per line (oxipng `FilterStrategy::Predefined`).
    predefined: []const u8,
};

fn maxLineLen(img: *const Image) usize {
    return (@as(usize, img.width) * img.bitsPerPixel() + 7) / 8;
}

/// oxipng `PngImage::filter_image`. Writes the filtered data to `out`
/// (`rawDataSize` bytes) and, for a heuristic, the filter of each line to
/// `used`. Returns the number of lines.
fn filterImage(img: *const Image, spec: FilterSpec, out: []u8, used: []u8, scratch: *Scratch) usize {
    const bpp = img.filterBpp();
    var it = img.lines();
    var prev: []const u8 = &.{};
    var prev_pass: ?u8 = null;
    var pos: usize = 0;
    var n: usize = 0;
    var bigrams: Bigrams = .{ .seen = scratch.seen, .touched = scratch.touched };
    while (it.next()) |line| : (n += 1) {
        if (prev.len == 0 or prev_pass != line.pass) {
            prev = scratch.zeros[0..line.data.len];
            prev_pass = line.pass;
        }
        const dst = out[pos..][0 .. line.data.len + 1];
        pos += dst.len;
        switch (spec) {
            .predefined => |p| filterLine(if (n < p.len) p[n] else 0, bpp, line.data, prev, dst),
            .strategy => |s| switch (s) {
                .bigrams => {
                    var best: u8 = 0;
                    if (std.mem.allEqual(u8, line.data, 0)) {
                        filterLine(0, bpp, line.data, prev, dst);
                    } else {
                        bigrams.best_size = std.math.maxInt(usize);
                        const best_line = scratch.best_line[0..dst.len];
                        for (0..5) |f| {
                            filterLine(@intCast(f), bpp, line.data, prev, dst);
                            if (bigrams.evaluate(dst)) {
                                @memcpy(best_line, dst);
                                best = @intCast(f);
                            }
                        }
                        @memcpy(dst, best_line);
                    }
                    used[n] = best;
                },
                else => filterLine(@intFromEnum(s), bpp, line.data, prev, dst),
            },
        }
        prev = line.data;
    }
    // Leave the bigram table clean for the next image.
    for (bigrams.touched[0..bigrams.n_touched]) |idx| bigrams.seen[idx] = false;
    return n;
}

fn lineCount(img: *const Image) usize {
    var it = img.lines();
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

// --- deflate ------------------------------------------------------------------------

/// zlib-compresses `data` into `out`; null when it does not fit.
fn zlibInto(comp: *deflate.Compressor, data: []const u8, out: []u8) ?usize {
    const n = deflate.libdeflate_zlib_compress(comp, data.ptr, data.len, out.ptr, out.len);
    return if (n == 0) null else n;
}

/// oxipng `Deflater::deflate`: a new buffer, or null when the result would
/// be longer than `max`.
fn zlibAlloc(level: u8, data: []const u8, max: ?usize) Error!?[]u8 {
    const comp = deflate.libdeflate_alloc_compressor(level) orelse return error.OutOfMemory;
    defer deflate.libdeflate_free_compressor(comp);
    const bound = deflate.libdeflate_zlib_compress_bound(comp, data.len);
    const cap = if (max) |m| @min(m, bound) else bound;
    const buf = try gpa.alloc(u8, @max(cap, 1));
    const n = zlibInto(comp, data, buf) orelse {
        gpa.free(buf);
        return null;
    };
    return gpa.realloc(buf, n) catch buf[0..n];
}

fn inflate(alloc: Allocator, data: []const u8, out_size: usize) error{ OutOfMemory, BadData, TooLong }![]u8 {
    const out = try alloc.alloc(u8, out_size);
    const d = deflate.libdeflate_alloc_decompressor() orelse return error.OutOfMemory;
    defer deflate.libdeflate_free_decompressor(d);
    var actual: usize = 0;
    return switch (deflate.libdeflate_zlib_decompress(d, data.ptr, data.len, out.ptr, out.len, &actual)) {
        .success => out[0..actual],
        .insufficient_space => error.TooLong,
        else => error.BadData,
    };
}

// --- evaluation ----------------------------------------------------------------------

const Candidate = struct {
    image: *const Image,
    /// The compressed data (final round only), gpa-owned.
    idat: ?[]u8 = null,
    est: usize,
    filter: Strategy,
    /// The filter of each line, for a heuristic strategy (gpa-owned).
    used: ?[]u8 = null,
    nth: usize,

    /// oxipng `Candidate::cmp_key` order.
    fn lessThan(a: *const Candidate, b: *const Candidate) bool {
        if (a.est != b.est) return a.est < b.est;
        if (a.image.data.len != b.image.data.len) return a.image.data.len < b.image.data.len;
        if (a.filter != b.filter) return @intFromEnum(a.filter) < @intFromEnum(b.filter);
        return a.nth > b.nth;
    }

    fn deinit(c: *Candidate) void {
        if (c.idat) |d| gpa.free(d);
        if (c.used) |u| gpa.free(u);
        c.idat = null;
        c.used = null;
    }

    fn filterSpec(c: *const Candidate) FilterSpec {
        return if (c.used) |u| .{ .predefined = u } else .{ .strategy = c.filter };
    }
};

const none_size = std.math.maxInt(usize);

/// oxipng `Evaluator`: images are queued by `tryImage` and all
/// (image, filter) trials run in parallel in `best`.
const Evaluator = struct {
    arena: Allocator,
    filters: FilterSet,
    level: u8,
    final_round: bool,
    images: std.ArrayList(*const Image) = .empty,
    best_size: usize = none_size,

    fn tryImage(e: *Evaluator, img: *const Image) Error!void {
        try e.images.append(e.arena, img);
    }

    fn setBestSize(e: *Evaluator, n: usize) void {
        e.best_size = @min(e.best_size, n);
    }

    const Shared = struct {
        e: *Evaluator,
        strategies: []const Strategy,
        next_job: std.atomic.Value(usize) = .init(0),
        best_size: std.atomic.Value(usize),
        failed: std.atomic.Value(bool) = .init(false),
        max_raw: usize,
        max_line: usize,
        max_lines: usize,
    };

    const Worker = struct {
        shared: *Shared,
        best: ?Candidate = null,

        fn run(w: *Worker) void {
            w.work() catch w.shared.failed.store(true, .monotonic);
        }

        fn work(w: *Worker) Error!void {
            const sh = w.shared;
            const e = sh.e;
            const comp = deflate.libdeflate_alloc_compressor(e.level) orelse return error.OutOfMemory;
            defer deflate.libdeflate_free_compressor(comp);
            const filtered = try gpa.alloc(u8, sh.max_raw);
            defer gpa.free(filtered);
            const bound = deflate.libdeflate_zlib_compress_bound(comp, sh.max_raw);
            const out = try gpa.alloc(u8, bound);
            defer gpa.free(out);
            const used = try gpa.alloc(u8, sh.max_lines);
            defer gpa.free(used);
            var scratch = try Scratch.init(sh.max_line);
            defer scratch.deinit();
            const total = e.images.items.len * sh.strategies.len;
            while (true) {
                if (sh.failed.load(.monotonic)) return;
                const job = sh.next_job.fetchAdd(1, .monotonic);
                if (job >= total) return;
                const nth = job / sh.strategies.len;
                const img = e.images.items[nth];
                const strategy = sh.strategies[job % sh.strategies.len];
                const raw_len = img.rawDataSize();
                const n_lines = filterImage(img, .{ .strategy = strategy }, filtered[0..raw_len], used, &scratch);
                const limit = sh.best_size.load(.monotonic);
                const cap = if (limit == none_size) bound else @min(limit, bound);
                const len = zlibInto(comp, filtered[0..raw_len], out[0..cap]) orelse continue;
                const est = img.estimatedOutputSize(len);
                const now = sh.best_size.load(.monotonic);
                if (now != none_size and est > now) continue;
                var cand: Candidate = .{ .image = img, .est = est, .filter = strategy, .nth = nth };
                if (w.best) |*b| {
                    if (!cand.lessThan(b)) {
                        _ = sh.best_size.fetchMin(est, .monotonic);
                        continue;
                    }
                }
                if (e.final_round) cand.idat = try gpa.dupe(u8, out[0..len]);
                if (strategy == .bigrams) cand.used = gpa.dupe(u8, used[0..n_lines]) catch |err| {
                    cand.deinit();
                    return err;
                };
                if (w.best) |*b| b.deinit();
                w.best = cand;
                _ = sh.best_size.fetchMin(est, .monotonic);
            }
        }
    };

    /// oxipng `get_best_candidate`.
    fn best(e: *Evaluator) Error!?Candidate {
        var buf: [6]Strategy = undefined;
        const strategies = e.filters.list(&buf);
        const total = e.images.items.len * strategies.len;
        if (total == 0) return null;
        var max_raw: usize = 0;
        var max_line: usize = 0;
        var max_lines: usize = 0;
        for (e.images.items) |img| {
            max_raw = @max(max_raw, img.rawDataSize());
            max_line = @max(max_line, maxLineLen(img));
            max_lines = @max(max_lines, lineCount(img));
        }
        var shared: Shared = .{
            .e = e,
            .strategies = strategies,
            .best_size = .init(e.best_size),
            .max_raw = max_raw,
            .max_line = max_line,
            .max_lines = max_lines,
        };
        const n_threads = @min(total, threadCount());
        const workers = try e.arena.alloc(Worker, n_threads);
        for (workers) |*w| w.* = .{ .shared = &shared };
        const threads = try e.arena.alloc(?std.Thread, n_threads);
        for (threads, workers, 0..) |*t, *w, i| {
            t.* = if (i == 0) null else std.Thread.spawn(.{}, Worker.run, .{w}) catch null;
        }
        workers[0].run();
        for (threads) |t| if (t) |th| th.join();
        // Spawning can fail: the main thread then ran those jobs.
        var result: ?Candidate = null;
        for (workers) |*w| {
            if (w.best) |*c| {
                if (result == null or c.lessThan(&result.?)) {
                    if (result) |*r| r.deinit();
                    result = c.*;
                } else c.deinit();
            }
        }
        if (shared.failed.load(.monotonic)) {
            if (result) |*r| r.deinit();
            return error.OutOfMemory;
        }
        return result;
    }
};

fn threadCount() usize {
    // (WebAssembly: one thread. A wasm thread is a new JS worker, and the
    // pool's threads are what parallelism there is.)
    if (@import("builtin").single_threaded or @import("builtin").cpu.arch.isWasm()) return 1;
    return @max(1, @min(std.Thread.getCpuCount() catch 1, 16));
}

// --- reductions -----------------------------------------------------------------------

fn newImage(arena: Allocator, img: Image) Error!*Image {
    const p = try arena.create(Image);
    p.* = img;
    return p;
}

fn reducedBitDepth16To8(arena: Allocator, png: *const Image) Error!?*Image {
    if (png.depth != 16) return null;
    var i: usize = 0;
    while (i + 1 < png.data.len) : (i += 2) if (png.data[i] != png.data[i + 1]) return null;
    const data = try arena.alloc(u8, png.data.len / 2);
    for (data, 0..) |*d, k| d.* = png.data[2 * k];
    var color = png.color;
    // (oxipng keeps the 16-bit tRNS value as is; it is reduced here so the
    // 8-bit image keeps its transparency.)
    if (color.trns) |t| {
        var ok = true;
        var nt: [3]u16 = .{ 0, 0, 0 };
        for (t, 0..) |v, k| {
            if (v >> 8 != v & 0xff) ok = false;
            nt[k] = v & 0xff;
        }
        color.trns = if (ok) nt else null;
    }
    return try newImage(arena, png.derive(color, 8, data));
}

fn reducedRgbToGrayscale(arena: Allocator, png: *const Image) Error!?*Image {
    if (!png.color.isRgb()) return null;
    const byte_depth = png.bytesPerChannel();
    const bpp = png.color.channels() * byte_depth;
    const last_color = 2 * byte_depth;
    const out = try arena.alloc(u8, png.data.len / bpp * (bpp - last_color));
    var o: usize = 0;
    var i: usize = 0;
    while (i + bpp <= png.data.len) : (i += bpp) {
        const p = png.data[i..][0..bpp];
        if (byte_depth == 1) {
            if (p[0] != p[1] or p[1] != p[2]) return null;
        } else if (!std.mem.eql(u8, p[0..2], p[2..4]) or !std.mem.eql(u8, p[2..4], p[4..6])) return null;
        const tail = p[last_color..];
        @memcpy(out[o..][0..tail.len], tail);
        o += tail.len;
    }
    const color: ColorType = if (png.color.kind == .rgb) blk: {
        var c: ColorType = .{ .kind = .gray };
        if (png.color.trns) |t| if (t[0] == t[1] and t[1] == t[2]) {
            c.trns = .{ t[0], 0, 0 };
        };
        break :blk c;
    } else .{ .kind = .gray_alpha };
    return try newImage(arena, png.derive(color, png.depth, out[0..o]));
}

/// Replicates the low `bits` of `v` up to 8 bits (oxipng's gray scaling).
fn replicate(v: u16, bit_depth: u8) u16 {
    var val = v;
    var bits: u8 = bit_depth;
    while (bits < 8) : (bits <<= 1) val = (val << @intCast(bits)) | val;
    return val;
}

fn expandedBitDepthTo8(arena: Allocator, png: *const Image) Error!?*Image {
    const bit_depth = png.depth;
    if (bit_depth >= 8) return null;
    const ppb: usize = 8 / bit_depth;
    const is_gray = png.color.kind == .gray;
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bit_depth)) - 1);
    var total: usize = 0;
    {
        var it = png.lines();
        while (it.next()) |line| total += line.num_pixels;
    }
    const out = try arena.alloc(u8, total);
    var o: usize = 0;
    var it = png.lines();
    while (it.next()) |line| {
        const start = o;
        outer: for (line.data) |byte0| {
            var byte = byte0;
            for (0..ppb) |_| {
                if (o - start == line.num_pixels) break :outer;
                byte = std.math.rotl(u8, byte, bit_depth);
                var val: u8 = byte & mask;
                if (is_gray) val = @truncate(replicate(val, bit_depth));
                out[o] = val;
                o += 1;
            }
        }
    }
    var color = png.color;
    if (color.kind == .gray) if (color.trns) |t| {
        color.trns = .{ replicate(t[0], bit_depth), 0, 0 };
    };
    return try newImage(arena, png.derive(color, 8, out[0..o]));
}

fn reducedBitDepthForced(arena: Allocator, png: *const Image, bit_depth: u8) Error!*Image {
    const num_bits: usize = bit_depth;
    const per: usize = 8 / num_bits;
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(num_bits)) - 1);
    const out = try arena.alloc(u8, png.data.len);
    var o: usize = 0;
    var it = png.lines();
    while (it.next()) |line| {
        var i: usize = 0;
        while (i < line.data.len) : (i += per) {
            var new_byte: u8 = 0;
            var shift: usize = 8;
            for (line.data[i..@min(i + per, line.data.len)]) |b| {
                shift -= num_bits;
                new_byte |= (b & mask) << @intCast(shift);
            }
            out[o] = new_byte;
            o += 1;
        }
    }
    var color = png.color;
    if (color.kind == .gray) if (color.trns) |t| {
        const trans = t[0];
        const reduced = (trans & 0xff) >> @intCast(8 - num_bits);
        color.trns = if (trans == replicate(reduced, bit_depth)) .{ reduced, 0, 0 } else null;
    };
    return newImage(arena, png.derive(color, bit_depth, out[0..o]));
}

fn reducedBitDepth8OrLess(arena: Allocator, png: *const Image) Error!?*Image {
    if (png.depth != 8 or png.color.channels() != 1) return null;
    var bit_depth: u8 = undefined;
    if (png.color.kind == .indexed) {
        const n = png.color.palette.len;
        bit_depth = if (n <= 2) 1 else if (n <= 4) 2 else if (n <= 16) 4 else return null;
    } else {
        var minimum_bits: u8 = 1;
        var mask: u8 = 1;
        var divisions: usize = 7;
        for (png.data) |b| {
            if (b == 0 or b == 255) continue;
            try_depth: while (true) {
                var byte = std.math.rotl(u8, b, minimum_bits);
                const compare = byte & mask;
                for (0..divisions) |_| {
                    byte = std.math.rotl(u8, byte, minimum_bits);
                    if (byte & mask != compare) {
                        minimum_bits <<= 1;
                        if (minimum_bits == 8) return null;
                        mask = @intCast((@as(u16, 1) << @intCast(minimum_bits)) - 1);
                        divisions = 8 / @as(usize, minimum_bits) - 1;
                        continue :try_depth;
                    }
                }
                break;
            }
        }
        bit_depth = minimum_bits;
    }
    return try reducedBitDepthForced(arena, png, bit_depth);
}

const Adam7 = struct { x_shift: u32, y_shift: u32, x_step: u32, y_step: u32 };

fn adam7(pass: u8) Adam7 {
    return switch (pass) {
        1 => .{ .x_shift = 0, .y_shift = 0, .x_step = 8, .y_step = 8 },
        2 => .{ .x_shift = 4, .y_shift = 0, .x_step = 8, .y_step = 8 },
        3 => .{ .x_shift = 0, .y_shift = 4, .x_step = 4, .y_step = 8 },
        4 => .{ .x_shift = 2, .y_shift = 0, .x_step = 4, .y_step = 4 },
        5 => .{ .x_shift = 0, .y_shift = 2, .x_step = 2, .y_step = 4 },
        6 => .{ .x_shift = 1, .y_shift = 0, .x_step = 2, .y_step = 2 },
        else => .{ .x_shift = 0, .y_shift = 1, .x_step = 1, .y_step = 2 },
    };
}

/// oxipng `changed_interlacing(png, false)`.
fn deinterlaced(arena: Allocator, png0: *const Image) Error!?*Image {
    if (!png0.interlaced) return null;
    const orig_depth = png0.depth;
    const png = (try expandedBitDepthTo8(arena, png0)) orelse png0;
    const bpp = png.bitsPerPixel() / 8;
    const bytes_per_line = bpp * png.width;
    const data = try arena.alloc(u8, bytes_per_line * png.height);
    @memset(data, 0);
    var current_pass: u8 = 1;
    var pc = adam7(current_pass);
    var current_y: usize = pc.y_shift;
    var it = png.lines();
    while (it.next()) |line| {
        var i: usize = 0;
        while ((i + 1) * bpp <= line.data.len) : (i += 1) {
            const x = pc.x_shift + i * pc.x_step;
            const index = current_y * bytes_per_line + x * bpp;
            @memcpy(data[index..][0..bpp], line.data[i * bpp ..][0..bpp]);
        }
        current_y += pc.y_step;
        if (current_y >= png.height) {
            if (current_pass == 7) break;
            current_pass += 1;
            if (current_pass == 2 and png.width <= 4) current_pass += 1;
            if (current_pass == 3 and png.height <= 4) current_pass += 1;
            if (current_pass == 4 and png.width <= 2) current_pass += 1;
            if (current_pass == 5 and png.height <= 2) current_pass += 1;
            if (current_pass == 6 and png.width == 1) current_pass += 1;
            if (current_pass == 7 and png.height == 1) break;
            pc = adam7(current_pass);
            current_y = pc.y_shift;
        }
    }
    var new = png.derive(png.color, png.depth, data);
    new.interlaced = false;
    const p = try newImage(arena, new);
    if (p.depth != orig_depth) return try reducedBitDepthForced(arena, p, orig_depth);
    return p;
}

/// A small insertion-ordered color set (oxipng's `IndexSet`) of at most
/// 256 entries, keyed by up to 4 bytes.
const ColorIndex = struct {
    keys: [1024]u32 = undefined,
    vals: [1024]u16 = undefined,
    used: [1024]bool = @splat(false),
    order: [256]u32 = undefined,
    len: usize = 0,

    /// The index of `key`, inserting it; null on the 257th color.
    fn insert(s: *ColorIndex, key: u32) ?u8 {
        var h: usize = @intCast((key *% 0x9E3779B1) >> 22);
        while (s.used[h]) : (h = (h + 1) & 1023) {
            if (s.keys[h] == key) return @intCast(s.vals[h]);
        }
        if (s.len == 256) return null;
        s.used[h] = true;
        s.keys[h] = key;
        s.vals[h] = @intCast(s.len);
        s.order[s.len] = key;
        s.len += 1;
        return @intCast(s.len - 1);
    }
};

const INDEXED_MAX_DIFF: usize = 20000;

fn reducedToIndexed(arena: Allocator, png: *const Image, allow_grayscale: bool) Error!?*Image {
    if (png.depth != 8) return null;
    if (png.color.kind == .indexed) return null;
    if (!allow_grayscale and png.color.isGray()) return null;
    const ch = png.color.channels();
    const n_px = png.data.len / ch;
    const out = try arena.alloc(u8, n_px);
    var set: ColorIndex = .{};
    var last_key: u32 = 0;
    var last_idx: ?u8 = null;
    for (0..n_px) |i| {
        const p = png.data[i * ch ..][0..ch];
        var key: u32 = 0;
        for (p) |b| key = (key << 8) | b;
        if (last_idx == null or key != last_key) {
            last_idx = set.insert(key) orelse return null;
            last_key = key;
        }
        out[i] = last_idx.?;
    }
    const palette = try arena.alloc(Rgba, set.len);
    for (set.order[0..set.len], palette) |key, *e| {
        switch (png.color.kind) {
            .gray => {
                const v: u8 = @truncate(key);
                const transparent = if (png.color.trns) |t| @as(u8, @truncate(t[0])) == v else false;
                e.* = .{ v, v, v, if (transparent) 0 else 255 };
            },
            .rgb => {
                const c: [3]u8 = .{ @truncate(key >> 16), @truncate(key >> 8), @truncate(key) };
                const transparent = if (png.color.trns) |t|
                    @as(u8, @truncate(t[0])) == c[0] and @as(u8, @truncate(t[1])) == c[1] and @as(u8, @truncate(t[2])) == c[2]
                else
                    false;
                e.* = .{ c[0], c[1], c[2], if (transparent) 0 else 255 };
            },
            .gray_alpha => {
                const v: u8 = @truncate(key >> 8);
                e.* = .{ v, v, v, @truncate(key) };
            },
            .rgba => e.* = .{ @truncate(key >> 24), @truncate(key >> 16), @truncate(key >> 8), @truncate(key) },
            .indexed => unreachable,
        }
    }
    return try newImage(arena, png.derive(.{ .kind = .indexed, .palette = palette }, 8, out));
}

/// oxipng `reduced_alpha_channel` (with `optimize_alpha` off): drops an
/// alpha channel that is opaque everywhere.
fn reducedAlphaChannel(arena: Allocator, png: *const Image) Error!?*Image {
    if (!png.color.hasAlpha()) return null;
    const bpp = png.filterBpp();
    const cb = bpp - png.bytesPerChannel();
    var i: usize = 0;
    while (i < png.data.len) : (i += bpp) {
        for (png.data[i + cb .. i + bpp]) |b| if (b != 255) return null;
    }
    const out = try arena.alloc(u8, png.data.len / bpp * cb);
    var o: usize = 0;
    i = 0;
    while (i < png.data.len) : (i += bpp) {
        @memcpy(out[o..][0..cb], png.data[i..][0..cb]);
        o += cb;
    }
    const color: ColorType = .{ .kind = if (png.color.kind == .gray_alpha) .gray else .rgb };
    return try newImage(arena, png.derive(color, png.depth, out));
}

fn indexedToChannels(arena: Allocator, png: *const Image, allow_grayscale: bool) Error!?*Image {
    if (png.depth != 8 or png.color.kind != .indexed) return null;
    const palette = png.color.palette;
    var is_gray = false;
    if (allow_grayscale) {
        is_gray = true;
        for (palette) |c| if (c[0] != c[1] or c[1] != c[2]) {
            is_gray = false;
        };
    }
    var has_alpha = false;
    for (palette) |c| if (c[3] != 255) {
        has_alpha = true;
    };
    const kind: Kind = if (is_gray) (if (has_alpha) .gray_alpha else .gray) else if (has_alpha) .rgba else .rgb;
    const color: ColorType = .{ .kind = kind };
    const out_size = color.channels() * png.data.len;
    if (out_size - png.data.len > INDEXED_MAX_DIFF) return null;
    const ch_start: usize = if (is_gray) 2 else 0;
    const ch_end: usize = if (has_alpha) 3 else 2;
    const data = try arena.alloc(u8, out_size);
    const black: Rgba = .{ 0, 0, 0, 255 };
    var o: usize = 0;
    for (png.data) |b| {
        const c = if (b < palette.len) palette[b] else black;
        const part = c[ch_start .. ch_end + 1];
        @memcpy(data[o..][0..part.len], part);
        o += part.len;
    }
    return try newImage(arena, png.derive(color, 8, data));
}

fn reducedPalette(arena: Allocator, png: *const Image) Error!?*Image {
    if (png.depth != 8 or png.color.kind != .indexed) return null;
    const palette = png.color.palette;
    var used: [256]bool = @splat(false);
    for (png.data) |b| used[b] = true;
    const black: Rgba = .{ 0, 0, 0, 255 };
    var condensed: [256]Rgba = undefined;
    var n: usize = 0;
    var byte_map: [256]u8 = @splat(0);
    var did_change = false;
    for (used, 0..) |u, i| {
        if (!u) continue;
        const color = if (i < palette.len) palette[i] else black;
        var idx: usize = n;
        for (condensed[0..n], 0..) |c, k| if (std.mem.eql(u8, &c, &color)) {
            idx = k;
            break;
        };
        if (idx == n) {
            condensed[n] = color;
            n += 1;
        }
        byte_map[i] = @intCast(idx);
        if (idx != i) did_change = true;
    }
    var data: []u8 = undefined;
    if (did_change) {
        data = try arena.alloc(u8, png.data.len);
        for (data, png.data) |*d, b| d.* = byte_map[b];
    } else if (n != palette.len) {
        data = png.data;
    } else return null;
    const new_palette = try arena.dupe(Rgba, condensed[0..n]);
    return try newImage(arena, png.derive(.{ .kind = .indexed, .palette = new_palette }, 8, data));
}

fn mostPopularEdgeColor(num_colors: usize, png: *const Image) ?usize {
    var counts: [256]u32 = @splat(0);
    var it = png.lines();
    while (it.next()) |line| {
        if (line.data.len >= 2) {
            counts[line.data[0]] += 1;
            counts[line.data[line.data.len - 1]] += 1;
        }
    }
    // Rust's `max_by_key` keeps the last maximum.
    var max_i: usize = 0;
    for (counts[0..@min(num_colors, 256)], 0..) |c, i| if (c >= counts[max_i]) {
        max_i = i;
    };
    var max_equal: usize = 0;
    for (counts) |c| if (c == counts[max_i]) {
        max_equal += 1;
    };
    if (max_equal > 1) return null;
    return max_i;
}

fn sortedPalette(arena: Allocator, png: *const Image) Error!?*Image {
    if (png.depth != 8 or png.color.kind != .indexed or png.color.palette.len <= 1) return null;
    const palette = png.color.palette;
    const Entry = struct { i: usize, c: Rgba };
    var enumerated: std.ArrayList(Entry) = .empty;
    for (palette, 0..) |c, i| try enumerated.append(arena, .{ .i = i, .c = c });
    const keep_first = mostPopularEdgeColor(palette.len, png);
    const first: ?Entry = if (keep_first) |f| enumerated.orderedRemove(f) else null;
    const S = struct {
        fn val(c: Rgba) i32 {
            const a: i32 = c[3];
            return ((a & 0xFE) << 18) + (a & 0x01) - @as(i32, c[0]) * 299 - @as(i32, c[1]) * 587 - @as(i32, c[2]) * 114;
        }
        fn less(_: void, a: Entry, b: Entry) bool {
            return val(a.c) < val(b.c);
        }
    };
    std.mem.sort(Entry, enumerated.items, {}, S.less);
    if (first) |f| try enumerated.insert(arena, 0, f);
    var identity = true;
    for (enumerated.items, 0..) |e, k| if (e.i != k) {
        identity = false;
    };
    if (identity) return null;
    var byte_map: [256]u8 = @splat(0);
    const new_palette = try arena.alloc(Rgba, enumerated.items.len);
    for (enumerated.items, 0..) |e, k| {
        byte_map[e.i] = @intCast(k);
        new_palette[k] = e.c;
    }
    const data = try arena.alloc(u8, png.data.len);
    for (data, png.data) |*d, b| d.* = byte_map[b];
    return try newImage(arena, png.derive(.{ .kind = .indexed, .palette = new_palette }, 8, data));
}

const Edge = struct { i: u8, j: u8, w: u32 };

const CoOccurrence = struct {
    num_colors: usize,
    data: []u32,
    edges: []Edge,

    fn from(arena: Allocator, png: *const Image) Error!?CoOccurrence {
        if (png.depth != 8 or png.color.kind != .indexed or png.color.palette.len <= 2) return null;
        const n = png.color.palette.len;
        const data = try arena.alloc(u32, n * n);
        @memset(data, 0);
        var prev: ?[]const u8 = null;
        var it = png.lines();
        while (it.next()) |line| {
            var prev_val: ?usize = null;
            for (line.data, 0..) |v, i| {
                const val: usize = v;
                if (prev_val) |pv| {
                    if (pv < n and val < n) data[pv * n + val] += 1;
                }
                prev_val = val;
                if (prev) |p| if (i < p.len and p[i] < n and val < n) {
                    data[@as(usize, p[i]) * n + val] += 1;
                };
            }
            prev = line.data;
        }
        for (0..n) |i| {
            const row_start = i * n;
            for (0..i + 1) |j| {
                const opposite = j * n + i;
                data[row_start + j] += data[opposite];
                data[opposite] = data[row_start + j];
            }
        }
        var edges: std.ArrayList(Edge) = .empty;
        for (0..n) |i| {
            for (0..i) |j| {
                const val = data[i * n + j];
                if (val > 0) try edges.append(arena, .{ .i = @intCast(j), .j = @intCast(i), .w = val });
            }
        }
        const S = struct {
            fn less(_: void, a: Edge, b: Edge) bool {
                return a.w > b.w;
            }
        };
        std.mem.sort(Edge, edges.items, {}, S.less);
        if (edges.items.len == 0) return null;
        return .{ .num_colors = n, .data = data, .edges = edges.items };
    }

    fn row(m: *const CoOccurrence, r: usize) []const u32 {
        return m.data[r * m.num_colors ..][0..m.num_colors];
    }

    fn mostPopularColor(m: *const CoOccurrence) struct { usize, u32 } {
        var best: struct { usize, u32 } = .{ 0, 0 };
        for (0..m.num_colors) |i| {
            var sum: u32 = 0;
            for (m.row(i)) |v| sum +%= v;
            if (sum > best[1]) best = .{ i, sum };
        }
        best[1] /= 4;
        return best;
    }
};

fn ezengReindex(arena: Allocator, m: *const CoOccurrence) Error![]usize {
    var remapping: std.ArrayList(usize) = .empty;
    try remapping.appendSlice(arena, &.{ m.edges[0].i, m.edges[0].j });
    const Sum = struct { usize, u32 };
    var sums: std.ArrayList(Sum) = .empty;
    var best_sum_pos: usize = 0;
    var best_sum: Sum = .{ 0, 0 };
    for (0..m.num_colors) |i| {
        const r = m.row(i);
        if (i == remapping.items[0] or i == remapping.items[1]) continue;
        const s: Sum = .{ i, r[remapping.items[0]] + r[remapping.items[1]] };
        if (s[1] > best_sum[1]) {
            best_sum_pos = sums.items.len;
            best_sum = s;
        }
        try sums.append(arena, s);
    }
    while (sums.items.len > 0) {
        // (oxipng takes color 0 when no sum is positive, which cannot
        // happen on a connected pixel grid; take the first left instead.)
        const best_index = if (best_sum[1] == 0) sums.items[best_sum_pos][0] else best_sum[0];
        const mlen = remapping.items.len;
        var best_pos: usize = 0;
        var best_cost: i64 = std.math.maxInt(i64);
        var cross_cost: i64 = 0;
        const best_row = m.row(best_index);
        for (0..mlen + 1) |p| {
            var new_cost: i64 = 0;
            for (0..mlen) |k| {
                const dist: usize = if (k < p) p - k else k + 1 - p;
                new_cost += @as(i64, best_row[remapping.items[k]]) * @as(i64, @intCast(dist));
            }
            const total = new_cost + cross_cost;
            if (total < best_cost) {
                best_cost = total;
                best_pos = p;
            }
            if (p < mlen) {
                const row_p = m.row(remapping.items[p]);
                for (remapping.items[p + 1 .. mlen]) |rb| cross_cost += row_p[rb];
                for (remapping.items[0..p]) |ra| cross_cost -= row_p[ra];
            }
        }
        try remapping.insert(arena, best_pos, best_index);
        _ = sums.swapRemove(best_sum_pos);
        if (sums.items.len > 0) {
            best_sum_pos = 0;
            best_sum = .{ 0, 0 };
            for (sums.items, 0..) |*s, i| {
                s[1] += best_row[s[0]];
                if (s[1] > best_sum[1]) {
                    best_sum_pos = i;
                    best_sum = s.*;
                }
            }
        }
    }
    return remapping.items;
}

fn battiatoReindex(arena: Allocator, m: *const CoOccurrence) Error![]usize {
    const n = m.num_colors;
    var chains: std.ArrayList(std.ArrayList(usize)) = .empty;
    const vx = try arena.alloc([2]usize, n);
    @memset(vx, .{ 0, 0 });
    for (m.edges) |e| {
        const i: usize = e.i;
        const j: usize = e.j;
        const vi = vx[i];
        const vj = vx[j];
        if (vi[0] == 0 and vj[0] == 0) {
            vx[i] = .{ 1, chains.items.len };
            vx[j] = .{ 1, chains.items.len };
            var c: std.ArrayList(usize) = .empty;
            try c.appendSlice(arena, &.{ i, j });
            try chains.append(arena, c);
        } else if (vi[0] == 0 and vj[0] == 1) {
            vx[i] = .{ 1, vj[1] };
            vx[j][0] = 2;
            const chain = &chains.items[vj[1]];
            if (chain.items[0] == j) try chain.insert(arena, 0, i) else try chain.append(arena, i);
        } else if (vi[0] == 1 and vj[0] == 0) {
            vx[j] = .{ 1, vi[1] };
            vx[i][0] = 2;
            const chain = &chains.items[vi[1]];
            if (chain.items[0] == i) try chain.insert(arena, 0, j) else try chain.append(arena, j);
        } else if (vi[0] == 1 and vj[0] == 1 and vi[1] != vj[1]) {
            vx[i][0] = 2;
            vx[j][0] = 2;
            const a, const b = if (vi[1] < vj[1]) .{ i, j } else .{ j, i };
            const ca = vx[a][1];
            const cb = vx[b][1];
            const chainb = chains.items[cb];
            chains.items[cb] = .empty;
            for (chainb.items) |v| vx[v][1] = ca;
            const chaina = &chains.items[ca];
            if (chaina.items[0] == a and chainb.items[0] == b) {
                for (chainb.items) |v| try chaina.insert(arena, 0, v);
            } else if (chaina.items[0] == a) {
                try chaina.insertSlice(arena, 0, chainb.items);
            } else if (chainb.items[0] == b) {
                try chaina.appendSlice(arena, chainb.items);
            } else {
                const pos = chaina.items.len;
                for (chainb.items) |v| try chaina.insert(arena, pos, v);
            }
        }
        if (chains.items[0].items.len == n) break;
    }
    var out: std.ArrayList(usize) = .empty;
    for (chains.items) |c| try out.appendSlice(arena, c.items);
    for (vx, 0..) |v, i| if (v[0] == 0) try out.append(arena, i);
    return out.items;
}

fn pairwiseSwapSearch(remapping: []usize, m: *const CoOccurrence, max_dist: u8) void {
    const num_colors = remapping.len;
    const b_limit: usize = @as(usize, max_dist) + 1;
    var swaps: usize = 2;
    while (swaps >= 2) {
        swaps = 0;
        for (0..num_colors - 1) |a| {
            var b = a + 1;
            while (b < @min(a + b_limit, num_colors)) : (b += 1) {
                const row_a = m.row(remapping[a]);
                const row_b = m.row(remapping[b]);
                var delta: i64 = 0;
                const dist: i64 = @intCast(b - a);
                for (remapping[0..a]) |vi| delta += (@as(i64, row_a[vi]) - row_b[vi]) * dist;
                for (remapping[a + 1 .. b], a + 1..) |vi, i| {
                    const dist_diff: i64 = @as(i64, @intCast(a + b)) - 2 * @as(i64, @intCast(i));
                    delta += (@as(i64, row_a[vi]) - row_b[vi]) * dist_diff;
                }
                for (remapping[b + 1 ..]) |vi| delta -= (@as(i64, row_a[vi]) - row_b[vi]) * dist;
                if (delta < 0) {
                    std.mem.swap(usize, &remapping[a], &remapping[b]);
                    swaps += 1;
                }
            }
        }
    }
}

fn applyMostPopularColor(remapping: []usize, m: *const CoOccurrence, min: usize) void {
    const mp = m.mostPopularColor();
    if (mp[1] < min) return;
    const first_idx = std.mem.indexOfScalar(usize, remapping, mp[0]) orelse return;
    if (first_idx >= remapping.len / 2) {
        std.mem.reverse(usize, remapping);
        std.mem.rotate(usize, remapping, remapping.len - (first_idx + 1) % remapping.len);
    } else {
        std.mem.rotate(usize, remapping, first_idx);
    }
}

fn applyPaletteReorder(arena: Allocator, png: *const Image, remapping: []const usize) Error!?*Image {
    if (png.color.kind != .indexed) return null;
    const palette = png.color.palette;
    if (remapping.len != palette.len) return null;
    var identity = true;
    for (remapping, 0..) |v, i| if (v != i) {
        identity = false;
    };
    if (identity) return null;
    const new_palette = try arena.alloc(Rgba, palette.len);
    var byte_map: [256]u8 = @splat(0);
    for (remapping, 0..) |v, i| {
        new_palette[i] = palette[v];
        byte_map[v] = @intCast(i);
    }
    const data = try arena.alloc(u8, png.data.len);
    for (data, png.data) |*d, b| d.* = byte_map[b];
    return try newImage(arena, png.derive(.{ .kind = .indexed, .palette = new_palette }, 8, data));
}

fn sortedPaletteEzeng(arena: Allocator, png: *const Image, m: *const CoOccurrence, max_swap_dist: u8) Error!?*Image {
    const remapping = try ezengReindex(arena, m);
    pairwiseSwapSearch(remapping, m, max_swap_dist);
    applyMostPopularColor(remapping, m, png.data.len * 3 / 20);
    return applyPaletteReorder(arena, png, remapping);
}

fn sortedPaletteBattiato(arena: Allocator, png: *const Image, m: *const CoOccurrence) Error!?*Image {
    const remapping = try battiatoReindex(arena, m);
    applyMostPopularColor(remapping, m, 0);
    return applyPaletteReorder(arena, png, remapping);
}

/// oxipng `perform_reductions`: returns the baseline image, and queues the
/// alternatives in `eval`.
fn performReductions(arena: Allocator, png0: *const Image, opts: *const Options, eval: *Evaluator) Error!*const Image {
    var png = png0;
    var evaluation_added = false;
    const effort: u8 = switch (opts.compression) {
        0...9 => 0,
        10 => 1,
        11 => if (opts.filters.len() <= 4) 2 else 3,
        else => 4,
    };
    if (opts.bit_depth_reduction) if (try reducedBitDepth16To8(arena, png)) |r| {
        png = r;
    };
    if (opts.color_type_reduction and opts.grayscale_reduction) if (try reducedRgbToGrayscale(arena, png)) |r| {
        png = r;
    };
    if (opts.bit_depth_reduction) if (try expandedBitDepthTo8(arena, png)) |r| {
        png = r;
    };
    if (opts.interlace) |il| if (!il) if (try deinterlaced(arena, png)) |r| {
        png = r;
    };

    var baseline = png;
    if (opts.palette_reduction) {
        if (try reducedPalette(arena, png)) |r| {
            png = r;
            if (std.mem.eql(u8, png.data, baseline.data)) baseline = png;
        }
        if (try sortedPalette(arena, png)) |r| png = r;
        if (png != baseline) {
            try eval.tryImage(png);
            evaluation_added = true;
        }
    }

    if (opts.color_type_reduction) if (try reducedAlphaChannel(arena, png)) |r| {
        png = r;
        if (png.color.hasTrns() and baseline.data.len -% png.data.len <= 1000) {
            try eval.tryImage(png);
            evaluation_added = true;
        } else baseline = png;
    };

    if (effort >= 3 and opts.color_type_reduction) if (try indexedToChannels(arena, png, opts.grayscale_reduction)) |r| {
        try eval.tryImage(r);
        evaluation_added = true;
    };

    var indexed: ?*const Image = null;
    if (opts.color_type_reduction and opts.palette_reduction) if (try reducedToIndexed(arena, png, opts.grayscale_reduction)) |r| {
        const new: *const Image = (try sortedPalette(arena, r)) orelse r;
        if (png.data.len -% new.data.len <= INDEXED_MAX_DIFF) {
            try eval.tryImage(new);
            evaluation_added = true;
        } else baseline = new;
        indexed = new;
    };

    if (effort >= 2 and opts.palette_reduction) {
        var palettes: std.ArrayList(ColorType) = .empty;
        try palettes.append(arena, baseline.color);
        const input = indexed orelse png;
        if (try CoOccurrence.from(arena, input)) |matrix| {
            const max_swap_dist: u8 = if (effort >= 3) 50 else 1;
            if (try sortedPaletteEzeng(arena, input, &matrix, max_swap_dist)) |r| {
                if (!containsColor(palettes.items, r.color)) {
                    try palettes.append(arena, r.color);
                    try eval.tryImage(r);
                    evaluation_added = true;
                }
            }
            if (effort >= 4) if (try sortedPaletteBattiato(arena, input, &matrix)) |r| {
                if (!containsColor(palettes.items, r.color)) {
                    try palettes.append(arena, r.color);
                    try eval.tryImage(r);
                    evaluation_added = true;
                }
            };
        }
    }

    if (opts.bit_depth_reduction) {
        const reduced = try reducedBitDepth8OrLess(arena, png);
        if (effort >= 3 or reduced == null) if (indexed) |ix| if (try reducedBitDepth8OrLess(arena, ix)) |ixr| {
            if (reduced == null or !std.mem.eql(u8, reduced.?.data, ixr.data)) {
                try eval.tryImage(ixr);
                evaluation_added = true;
            }
        };
        if (reduced) |r| {
            try eval.tryImage(r);
            evaluation_added = true;
        }
    }

    if (evaluation_added) try eval.tryImage(baseline);
    return baseline;
}

fn containsColor(list: []const ColorType, c: ColorType) bool {
    for (list) |x| if (x.eql(c)) return true;
    return false;
}

/// oxipng `optimize_raw`.
fn optimizeRaw(arena: Allocator, image: *const Image, opts: *const Options, max_size: ?usize) Error!?Candidate {
    const compression: u8 = if (opts.compression < 11) @min(5, opts.compression) else if (opts.filters.len() <= 4) 7 else 8;
    const eval_filters: FilterSet = if (opts.filters.len() <= 2) opts.filters else (FilterSet{}).with(.none).with(.bigrams);
    var eval: Evaluator = .{ .arena = arena, .filters = eval_filters, .level = compression, .final_round = opts.compression == compression };
    var new_image = try performReductions(arena, image, opts, &eval);
    var eval_result = try eval.best();
    errdefer if (eval_result) |*r| r.deinit();
    if (eval_result) |r| new_image = r.image;
    const reduction_occurred = !new_image.color.eql(image.color) or new_image.depth != image.depth or new_image.interlaced != image.interlaced;

    var result: Candidate = undefined;
    if (opts.idat_recoding or reduction_occurred) {
        result = (try performTrials(arena, new_image, opts, max_size, eval_result, eval_filters, compression)) orelse return null;
    } else {
        result = eval_result orelse return null;
    }
    if (result.idat != null and (max_size == null or result.est < max_size.?)) return result;
    result.deinit();
    return null;
}

/// oxipng `perform_trials`. Takes ownership of `eval_result`.
fn performTrials(arena: Allocator, image: *const Image, opts: *const Options, max_size: ?usize, eval_result0: ?Candidate, eval_filters: FilterSet, eval_level: u8) Error!?Candidate {
    var eval_result = eval_result0;
    errdefer if (eval_result) |*r| r.deinit();
    var filters = opts.filters;
    const fast_eval = filters.len() > 1 or eval_result != null;
    if (fast_eval) {
        if (eval_result != null) filters = filters.minus(eval_filters);
        if (filters.len() > 0) {
            var eval: Evaluator = .{ .arena = arena, .filters = filters, .level = eval_level, .final_round = opts.compression == eval_level };
            if (eval_result) |r| eval.setBestSize(r.est);
            try eval.tryImage(image);
            if (try eval.best()) |r| {
                if (eval_result) |*old| old.deinit();
                eval_result = r;
            }
        }
        var result = eval_result orelse return null;
        eval_result = null;
        errdefer result.deinit();
        if (result.idat == null) {
            const raw_len = result.image.rawDataSize();
            const filtered = try gpa.alloc(u8, raw_len);
            defer gpa.free(filtered);
            var scratch = try Scratch.init(maxLineLen(image));
            defer scratch.deinit();
            const used = try gpa.alloc(u8, lineCount(result.image) + 1);
            defer gpa.free(used);
            _ = filterImage(result.image, result.filterSpec(), filtered, used, &scratch);
            if (try zlibAlloc(opts.compression, filtered, max_size)) |idat| {
                result.est = result.image.estimatedOutputSize(idat.len);
                result.idat = idat;
            }
        }
        return result;
    }
    var eval: Evaluator = .{ .arena = arena, .filters = filters, .level = opts.compression, .final_round = true };
    if (max_size) |m| eval.setBestSize(m);
    try eval.tryImage(image);
    return eval.best();
}

// --- chunks ------------------------------------------------------------------------------

const Chunk = struct { name: [4]u8, data: []const u8 };

const Frame = struct {
    width: u32,
    height: u32,
    x_offset: u32,
    y_offset: u32,
    delay_num: u16,
    delay_den: u16,
    dispose_op: u8,
    blend_op: u8,
    data: std.ArrayList(u8) = .empty,
};

const PngData = struct {
    raw: *const Image,
    idat: []const u8,
    aux: std.ArrayList(Chunk),
    frames: std.ArrayList(Frame),
};

fn be32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

fn be16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .big);
}

fn nextChunk(data: []const u8, offset: *usize, fix_errors: bool, msg: *codecs.Message) Error!?Chunk {
    if (offset.* + 4 > data.len) return PngError.raise(.truncated, msg);
    const length: usize = be32(data[offset.*..]);
    if (data.len < offset.* + 12 + length) return PngError.raise(.truncated, msg);
    offset.* += 4;
    const start = offset.*;
    const name = data[start..][0..4].*;
    if (std.mem.eql(u8, &name, "IEND")) return null;
    offset.* += 4;
    const chunk = data[offset.*..][0..length];
    offset.* += length;
    const crc = be32(data[offset.*..]);
    offset.* += 4;
    if (!fix_errors and deflate.libdeflate_crc32(0, data[start..].ptr, 4 + length) != crc)
        return PngError.raise(.{ .crc_mismatch = name }, msg);
    return .{ .name = name, .data = chunk };
}

const display_chunks = [_]*const [4]u8{ "cICP", "iCCP", "sRGB", "pHYs", "acTL", "fcTL", "fdAT" };

fn keep(strip: Strip, name: *const [4]u8) bool {
    return switch (strip) {
        .none => true,
        .all => false,
        .safe => for (display_chunks) |d| {
            if (std.mem.eql(u8, d, name)) break true;
        } else false,
    };
}


/// The largest unfiltered image accepted (oxipng has no limit by default;
/// it is the decoders' limit here).
const max_raw_size: usize = if (@sizeOf(usize) > 4) 1 << 32 else std.math.maxInt(usize);

fn isName(c: Chunk, comptime name: *const [4]u8) bool {
    return std.mem.eql(u8, &c.name, name);
}

/// oxipng `PngImage::new`: inflates and unfilters.
fn decodeImage(arena: Allocator, shape: Image, compressed: []const u8, msg: *codecs.Message) Error!*Image {
    const raw_size = shape.rawDataSize();
    if (raw_size > max_raw_size) return PngError.raise(.{ .inflated_too_long = max_raw_size }, msg);
    const filtered = inflate(arena, compressed, raw_size) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLong => PngError.raise(.{ .inflated_too_long = raw_size }, msg),
        error.BadData => PngError.raise(.invalid_data, msg),
    };
    if (filtered.len != raw_size) return PngError.raise(.truncated, msg);
    const bpp = shape.filterBpp();
    const out = try arena.alloc(u8, raw_size);
    var it = ScanLines.init(shape.width, shape.height, shape.bitsPerPixel(), shape.interlaced, filtered, true);
    var o: usize = 0;
    var prev: []const u8 = &.{};
    var prev_pass: ?u8 = null;
    var zeros: []u8 = &.{};
    while (it.next()) |line| {
        if (prev.len == 0 or prev_pass != line.pass) {
            if (zeros.len < line.data.len) {
                zeros = try arena.alloc(u8, line.data.len);
                @memset(zeros, 0);
            }
            prev = zeros[0..line.data.len];
            prev_pass = line.pass;
        }
        const dst = out[o..][0..line.data.len];
        if (!unfilterLine(line.filter, bpp, line.data, prev, dst)) return PngError.raise(.invalid_data, msg);
        o += dst.len;
        prev = dst;
    }
    var img = shape;
    img.data = out[0..o];
    return newImage(arena, img);
}

/// oxipng `PngData::from_slice`.
fn parse(arena: Allocator, bytes: []const u8, opts: *const Options, msg: *codecs.Message) Error!PngData {
    if (bytes.len < 8) return PngError.raise(.truncated, msg);
    if (!std.mem.eql(u8, bytes[0..8], signature)) return PngError.raise(.not_png, msg);
    var offset: usize = 8;
    var idat: std.ArrayList(u8) = .empty;
    var aux: std.ArrayList(Chunk) = .empty;
    var frames: std.ArrayList(Frame) = .empty;
    var ihdr: ?[]const u8 = null;
    var plte: ?[]const u8 = null;
    var trns: ?[]const u8 = null;
    var sequence: u32 = 0;
    while (try nextChunk(bytes, &offset, opts.fix_errors, msg)) |chunk| {
        if (isName(chunk, "IDAT")) {
            if (idat.items.len == 0) try aux.append(arena, .{ .name = chunk.name, .data = &.{} });
            try idat.appendSlice(arena, chunk.data);
        } else if (isName(chunk, "IHDR")) {
            ihdr = chunk.data;
        } else if (isName(chunk, "PLTE")) {
            plte = chunk.data;
        } else if (isName(chunk, "tRNS")) {
            trns = chunk.data;
        } else if (keep(opts.strip, &chunk.name)) {
            if (isName(chunk, "caBX") or isName(chunk, "iDOT")) continue;
            if (isName(chunk, "fcTL") or isName(chunk, "fdAT")) {
                if (chunk.data.len < 4 or be32(chunk.data) != sequence) return PngError.raise(.apng_out_of_order, msg);
                sequence +%= 1;
                if (isName(chunk, "fcTL") and idat.items.len > 0) {
                    const d = chunk.data;
                    if (d.len < 26) return PngError.raise(.truncated, msg);
                    try frames.append(arena, .{
                        .width = be32(d[4..]),
                        .height = be32(d[8..]),
                        .x_offset = be32(d[12..]),
                        .y_offset = be32(d[16..]),
                        .delay_num = be16(d[20..]),
                        .delay_den = be16(d[22..]),
                        .dispose_op = d[24],
                        .blend_op = d[25],
                    });
                    continue;
                } else if (isName(chunk, "fdAT")) {
                    if (frames.items.len == 0) return PngError.raise(.apng_out_of_order, msg);
                    try frames.items[frames.items.len - 1].data.appendSlice(arena, chunk.data[4..]);
                    continue;
                }
            }
            try aux.append(arena, chunk);
        }
    }
    if (idat.items.len == 0) return PngError.raise(.{ .chunk_missing = "IDAT" }, msg);
    const h = ihdr orelse return PngError.raise(.{ .chunk_missing = "IHDR" }, msg);
    if (h.len < 13) return PngError.raise(.truncated, msg);
    const kind: Kind = switch (h[9]) {
        0, 2, 3, 4, 6 => @enumFromInt(h[9]),
        else => return PngError.raise(.invalid_data, msg),
    };
    const depth = h[8];
    const depth_ok = switch (kind) {
        .gray => depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16,
        .indexed => depth == 1 or depth == 2 or depth == 4 or depth == 8,
        else => depth == 8 or depth == 16,
    };
    if (!depth_ok) return PngError.raise(.invalid_data, msg);
    if (h[12] > 1) return PngError.raise(.invalid_data, msg);
    var color: ColorType = .{ .kind = kind };
    switch (kind) {
        .gray => if (trns) |t| if (t.len >= 2) {
            color.trns = .{ be16(t), 0, 0 };
        },
        .rgb => if (trns) |t| if (t.len >= 6) {
            color.trns = .{ be16(t), be16(t[2..]), be16(t[4..]) };
        },
        .indexed => if (plte) |p| {
            // (Entries past 256 cannot be referenced and are dropped.)
            const n = @min(p.len / 3, 256);
            const pal = try arena.alloc(Rgba, n);
            for (pal, 0..) |*e, i| e.* = .{ p[3 * i], p[3 * i + 1], p[3 * i + 2], 255 };
            if (trns) |t| for (pal[0..@min(n, t.len)], t[0..@min(n, t.len)]) |*e, a| {
                e[3] = a;
            };
            color.palette = pal;
        },
        else => {},
    }
    const width = be32(h[0..]);
    const height = be32(h[4..]);
    if (width == 0 or height == 0 or width > 0x7fff_ffff or height > 0x7fff_ffff) return PngError.raise(.invalid_data, msg);
    const shape: Image = .{ .width = width, .height = height, .depth = depth, .color = color, .interlaced = h[12] == 1, .data = &.{} };
    const raw = try decodeImage(arena, shape, idat.items, msg);
    return .{ .raw = raw, .idat = idat.items, .aux = aux, .frames = frames };
}

fn indexOfChunk(chunks: []const Chunk, comptime name: *const [4]u8) ?usize {
    for (chunks, 0..) |c, i| if (isName(c, name)) return i;
    return null;
}

fn extractIcc(arena: Allocator, data: []const u8) ?[]u8 {
    const nul = std.mem.indexOfScalar(u8, data, 0) orelse return null;
    if (nul + 1 >= data.len) return null;
    if (data[nul + 1] != 0) return null;
    const compressed = data[nul + 2 ..];
    const out_size = @min(@max(compressed.len * 10, 1000), 1_000_000);
    return inflate(arena, compressed, out_size) catch null;
}

fn srgbRenderingIntent(icc: []const u8) ?u8 {
    if (icc.len < 100) return null;
    const intent = icc[67];
    const id = icc[84..100];
    const known = [_]*const [16]u8{
        "\x29\xf8\x3d\xde\xaf\xf2\x55\xae\x78\x42\xfa\xe4\xca\x83\x39\x0d",
        "\xc9\x5b\xd6\x37\xe9\x5d\x8a\x3b\x0d\xf3\x8f\x99\xc1\x32\x03\x89",
        "\xfc\x66\x33\x78\x37\xe2\x88\x6b\xfd\x72\xe9\x83\x82\x28\xf1\xb8",
        "\x34\x56\x2a\xbf\x99\x4c\xcd\x06\x6d\x2c\x57\x21\xd0\xd6\x8c\x5d",
    };
    for (known) |k| if (std.mem.eql(u8, id, k)) return intent;
    if (std.mem.allEqual(u8, id, 0)) {
        const crc = deflate.libdeflate_crc32(0, icc.ptr, icc.len);
        if ((crc == 0x5d5129ce and icc.len == 3024) or (crc == 0x182ea552 and icc.len == 3144) or (crc == 0xf29e526d and icc.len == 3144)) return intent;
    }
    return null;
}

/// oxipng `preprocess_chunks`.
fn preprocessChunks(arena: Allocator, aux: *std.ArrayList(Chunk), opts: *Options) Error!void {
    const has_srgb = indexOfChunk(aux.items, "sRGB") != null;
    var allow_grayscale = !has_srgb or opts.strip != .none;
    if (indexOfChunk(aux.items, "iCCP")) |idx| {
        allow_grayscale = false;
        const may_replace = opts.strip != .none and keep(opts.strip, "sRGB");
        if (may_replace and has_srgb) {
            _ = aux.orderedRemove(idx);
            allow_grayscale = true;
        } else if (extractIcc(arena, aux.items[idx].data)) |icc| {
            const intent = if (may_replace) srgbRenderingIntent(icc) else null;
            if (intent) |i| {
                const d = try arena.alloc(u8, 1);
                d[0] = i;
                aux.items[idx] = .{ .name = "sRGB".*, .data = d };
                allow_grayscale = true;
            } else if (opts.idat_recoding) {
                const cur_len = aux.items[idx].data.len;
                if (cur_len > 0) if (try zlibAlloc(opts.compression, icc, cur_len - 1)) |compressed| {
                    defer gpa.free(compressed);
                    const d = try arena.alloc(u8, compressed.len + 5);
                    @memcpy(d[0..5], "icc\x00\x00");
                    @memcpy(d[5..], compressed);
                    aux.items[idx] = .{ .name = "iCCP".*, .data = d };
                };
            }
        }
    }
    if (!allow_grayscale and opts.grayscale_reduction) opts.grayscale_reduction = false;
    if (indexOfChunk(aux.items, "acTL") != null) {
        opts.interlace = null;
        opts.bit_depth_reduction = false;
        opts.color_type_reduction = false;
        opts.palette_reduction = false;
    }
}

/// oxipng `postprocess_chunks`.
fn postprocessChunks(aux: *std.ArrayList(Chunk), new: *const Image, orig: *const Image) void {
    const changed = new.depth != orig.depth or !new.color.eql(orig.color);
    const gray_changed = new.color.isGray() != orig.color.isGray();
    var i: usize = 0;
    while (i < aux.items.len) {
        const c = aux.items[i];
        const drop = (changed and (isName(c, "bKGD") or isName(c, "sBIT") or isName(c, "hIST"))) or
            (gray_changed and (isName(c, "sRGB") or isName(c, "iCCP")));
        if (drop) _ = aux.orderedRemove(i) else i += 1;
    }
}

/// oxipng `recompress_frames`.
fn recompressFrames(arena: Allocator, png: *PngData, opts: *const Options, filter: Strategy, msg: *codecs.Message) Error!void {
    if (!opts.idat_recoding or png.frames.items.len == 0) return;
    for (png.frames.items) |*frame| {
        var shape = png.raw.*;
        shape.width = frame.width;
        shape.height = frame.height;
        if (shape.width == 0 or shape.height == 0) return PngError.raise(.invalid_data, msg);
        const image = try decodeImage(arena, shape, frame.data.items, msg);
        const raw_len = image.rawDataSize();
        const filtered = try gpa.alloc(u8, raw_len);
        defer gpa.free(filtered);
        var scratch = try Scratch.init(maxLineLen(image));
        defer scratch.deinit();
        const used = try gpa.alloc(u8, lineCount(image) + 1);
        defer gpa.free(used);
        _ = filterImage(image, .{ .strategy = filter }, filtered, used, &scratch);
        if (frame.data.items.len == 0) continue;
        if (try zlibAlloc(opts.compression, filtered, frame.data.items.len - 1)) |data| {
            defer gpa.free(data);
            frame.data = .empty;
            try frame.data.appendSlice(arena, data);
        }
    }
}

const Writer = struct {
    list: std.ArrayList(u8) = .empty,

    fn chunk(w: *Writer, name: *const [4]u8, parts: []const []const u8) Allocator.Error!void {
        var len: usize = 0;
        for (parts) |p| len += p.len;
        try w.list.ensureUnusedCapacity(gpa, len + 12);
        w.list.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(len))));
        const start = w.list.items.len;
        w.list.appendSliceAssumeCapacity(name);
        for (parts) |p| w.list.appendSliceAssumeCapacity(p);
        const crc = deflate.libdeflate_crc32(0, w.list.items[start..].ptr, len + 4);
        w.list.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToBig(u32, crc)));
    }
};

fn isPlteSensitive(c: Chunk) bool {
    return isName(c, "bKGD") or isName(c, "hIST") or isName(c, "tRNS") or isName(c, "fcTL");
}

/// oxipng `PngData::output`. The result is gpa-owned.
fn output(arena: Allocator, png: *const PngData) Error![]u8 {
    var w: Writer = .{};
    errdefer w.list.deinit(gpa);
    try w.list.appendSlice(gpa, signature);
    const img = png.raw;
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.height, .big);
    ihdr[8] = img.depth;
    ihdr[9] = @intFromEnum(img.color.kind);
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = @intFromBool(img.interlaced);
    try w.chunk("IHDR", &.{&ihdr});
    const split = indexOfChunk(png.aux.items, "IDAT") orelse png.aux.items.len;
    const pre = png.aux.items[0..split];
    for (pre) |c| if (!isPlteSensitive(c)) try w.chunk(&c.name, &.{c.data});
    switch (img.color.kind) {
        .indexed => {
            const pal = img.color.palette;
            const plte = try arena.alloc(u8, pal.len * 3);
            var last: ?usize = null;
            for (pal, 0..) |p, i| {
                plte[3 * i ..][0..3].* = p[0..3].*;
                if (p[3] != 255) last = i;
            }
            try w.chunk("PLTE", &.{plte});
            if (last) |l| {
                const t = try arena.alloc(u8, l + 1);
                for (t, pal[0 .. l + 1]) |*a, p| a.* = p[3];
                try w.chunk("tRNS", &.{t});
            }
        },
        .gray => if (img.color.trns) |t| {
            var b: [2]u8 = undefined;
            std.mem.writeInt(u16, &b, t[0], .big);
            try w.chunk("tRNS", &.{&b});
        },
        .rgb => if (img.color.trns) |t| {
            var b: [6]u8 = undefined;
            for (0..3) |k| std.mem.writeInt(u16, b[2 * k ..][0..2], t[k], .big);
            try w.chunk("tRNS", &.{&b});
        },
        else => {},
    }
    var seq: u32 = 0;
    for (pre) |c| if (isPlteSensitive(c)) {
        try w.chunk(&c.name, &.{c.data});
        if (isName(c, "fcTL")) seq += 1;
    };
    try w.chunk("IDAT", &.{png.idat});
    for (png.frames.items) |f| {
        var d: [26]u8 = undefined;
        std.mem.writeInt(u32, d[0..4], seq, .big);
        std.mem.writeInt(u32, d[4..8], f.width, .big);
        std.mem.writeInt(u32, d[8..12], f.height, .big);
        std.mem.writeInt(u32, d[12..16], f.x_offset, .big);
        std.mem.writeInt(u32, d[16..20], f.y_offset, .big);
        std.mem.writeInt(u16, d[20..22], f.delay_num, .big);
        std.mem.writeInt(u16, d[22..24], f.delay_den, .big);
        d[24] = f.dispose_op;
        d[25] = f.blend_op;
        try w.chunk("fcTL", &.{&d});
        var s: [4]u8 = undefined;
        std.mem.writeInt(u32, &s, seq + 1, .big);
        try w.chunk("fdAT", &.{ &s, f.data.items });
        seq += 2;
    }
    if (split < png.aux.items.len) for (png.aux.items[split + 1 ..]) |c| {
        if (!isName(c, "IDAT")) try w.chunk(&c.name, &.{c.data});
    };
    try w.chunk("IEND", &.{});
    return w.list.toOwnedSlice(gpa);
}

/// oxipng `optimize_from_memory`. Returns a gpa-owned buffer (a copy of
/// the input when it cannot be improved); on `error.OptimizeFailed` the
/// reason is in `msg`.
pub fn optimize(input: []const u8, options: Options, msg: *codecs.Message) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var opts = options;
    var png = try parse(arena, input, &opts, msg);
    const orig = png.raw;
    try preprocessChunks(arena, &png.aux, &opts);
    const max_size: ?usize = if (opts.force) null else orig.estimatedOutputSize(png.idat.len);
    if (try optimizeRaw(arena, orig, &opts, max_size)) |result0| {
        var result = result0;
        defer result.deinit();
        png.raw = result.image;
        png.idat = result.idat.?;
        try recompressFrames(arena, &png, &opts, result.filter, msg);
        postprocessChunks(&png.aux, png.raw, orig);
        const out = try output(arena, &png);
        if (input.len <= out.len and !opts.force) {
            gpa.free(out);
            return gpa.dupe(u8, input);
        }
        return out;
    }
    const out = try output(arena, &png);
    if (input.len <= out.len and !opts.force) {
        gpa.free(out);
        return gpa.dupe(u8, input);
    }
    return out;
}

/// Optimizes an indexed 8-bit image (the quantizer's output) as a fresh
/// PNG: the reductions, filters and final compression of `optimize`.
pub fn encodeIndexed(width: u32, height: u32, palette: []const Rgba, indices: []u8, options: Options) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const image: Image = .{ .width = width, .height = height, .depth = 8, .color = .{ .kind = .indexed, .palette = palette }, .interlaced = false, .data = indices };
    var opts = options;
    opts.force = true;
    var png: PngData = .{ .raw = &image, .idat = &.{}, .aux = .empty, .frames = .empty };
    var result = (try optimizeRaw(arena, &image, &opts, null)) orelse return error.OutOfMemory;
    defer result.deinit();
    png.raw = result.image;
    png.idat = result.idat.?;
    return output(arena, &png);
}

// --- tests ---------------------------------------------------------------------------

const testing = std.testing;
const image_mod = @import("image.zig");
const png_mod = @import("png.zig");

fn expectSamePixels(a_png: []const u8, b_png: []const u8) !void {
    var msg: codecs.Message = .{};
    var a = try png_mod.decode(a_png, &msg);
    defer a.deinit();
    var b = try png_mod.decode(b_png, &msg);
    defer b.deinit();
    try testing.expectEqual(a.width, b.width);
    try testing.expectEqual(a.height, b.height);
    var a16 = try image_mod.convert(a, .Rgba16);
    defer a16.deinit();
    var b16 = try image_mod.convert(b, .Rgba16);
    defer b16.deinit();
    try testing.expectEqualSlices(u8, a16.data, b16.data);
}

fn roundTrip(img: image_mod.Image, opts: Options) ![]u8 {
    var msg: codecs.Message = .{};
    const src = try png_mod.encode(img, .fast, .none, &msg);
    defer gpa.free(src);
    const out = try optimize(src, opts, &msg);
    errdefer gpa.free(out);
    try expectSamePixels(src, out);
    try testing.expect(out.len <= src.len);
    return out;
}

fn fill(img: image_mod.Image, comptime f: fn (x: usize, y: usize, c: usize) u8) void {
    const ch = img.color.channels() * img.color.sampleBytes();
    for (0..img.height) |y| for (0..img.width) |x| for (0..ch) |c| {
        img.data[(y * img.width + x) * ch + c] = f(x, y, c);
    };
}

fn ihdrOf(p: []const u8) struct { depth: u8, kind: u8 } {
    return .{ .depth = p[24], .kind = p[25] };
}

test "optimize: few-color RGBA becomes a low-depth palette" {
    var img = try image_mod.Image.init(37, 21, .Rgba8);
    defer img.deinit();
    fill(img, struct {
        fn f(x: usize, y: usize, c: usize) u8 {
            const v: u8 = if ((x / 4 + y / 3) % 3 == 0) 200 else if ((x + y) % 5 == 0) 10 else 90;
            return if (c == 3) (if (x % 7 == 0) 0 else 255) else v +% @as(u8, @intCast(c * 20));
        }
    }.f);
    const out = try roundTrip(img, .{});
    defer gpa.free(out);
    try testing.expectEqual(@as(u8, 3), ihdrOf(out).kind);
    try testing.expect(ihdrOf(out).depth <= 4);
}

test "optimize: 16-bit gray with equal bytes, RGB that is gray, opaque alpha" {
    for ([_]image_mod.ColorType{ .L16, .Rgb8, .Rgba16, .La8, .Rgb16 }) |ct| {
        var img = try image_mod.Image.init(64, 33, ct);
        defer img.deinit();
        const ch = ct.channels();
        const sb = ct.sampleBytes();
        for (0..img.height) |y| for (0..img.width) |x| {
            const v: u8 = @truncate(x * 3 + y * 7);
            for (0..ch) |c| for (0..sb) |b| {
                img.data[((y * img.width + x) * ch + c) * sb + b] = if (c == 3 or (c == 1 and ch == 2)) 255 else v;
            };
        };
        const out = try roundTrip(img, .{});
        defer gpa.free(out);
        try testing.expectEqual(@as(u8, 8), ihdrOf(out).depth);
    }
}

test "optimize: noisy RGBA stays lossless with every option off" {
    var img = try image_mod.Image.init(50, 40, .Rgba8);
    defer img.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(img.data);
    var msg: codecs.Message = .{};
    const src = try png_mod.encode(img, .fast, .none, &msg);
    defer gpa.free(src);
    const opts: Options = .{
        .force = true,
        .bit_depth_reduction = false,
        .color_type_reduction = false,
        .palette_reduction = false,
        .grayscale_reduction = false,
        .filters = (FilterSet{}).with(.paeth),
    };
    const out = try optimize(src, opts, &msg);
    defer gpa.free(out);
    try expectSamePixels(src, out);
    // Random data cannot shrink: without `force` the input comes back.
    const same = try optimize(src, .{}, &msg);
    defer gpa.free(same);
    try testing.expect(same.len <= src.len);
}

test "optimize: errors" {
    var msg: codecs.Message = .{};
    try testing.expectError(error.OptimizeFailed, optimize("\xff\xd8\xff\xe0 not a png", .{}, &msg));
    try testing.expectEqualStrings("Invalid header detected; Not a PNG file", msg.slice());
    var img = try image_mod.Image.initZeroed(8, 8, .Rgb8);
    defer img.deinit();
    const src = try png_mod.encode(img, .fast, .none, &msg);
    defer gpa.free(src);
    try testing.expectError(error.OptimizeFailed, optimize(src[0 .. src.len - 20], .{}, &msg));
    try testing.expectEqualStrings("Missing data in the file; the file is truncated", msg.slice());
    const bad = try gpa.dupe(u8, src);
    defer gpa.free(bad);
    bad[30] ^= 1;
    try testing.expectError(error.OptimizeFailed, optimize(bad, .{}, &msg));
    try testing.expectEqualStrings("CRC mismatch in IHDR chunk; May be recoverable by using --fix", msg.slice());
    const fixed = try optimize(bad, .{ .fix_errors = true }, &msg);
    gpa.free(fixed);
}

test "optimize: interlaced input is de-interlaced" {
    var img = try image_mod.Image.init(13, 11, .Rgb8);
    defer img.deinit();
    fill(img, struct {
        fn f(x: usize, y: usize, c: usize) u8 {
            return @truncate(x * 17 + y * 5 + c * 80);
        }
    }.f);
    var msg: codecs.Message = .{};
    const plain = try png_mod.encode(img, .fast, .none, &msg);
    defer gpa.free(plain);
    // Build an interlaced copy by hand: Adam7 passes, filter None.
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    for (1..8) |p| {
        const a = adam7(@intCast(p));
        var y: usize = a.y_shift;
        while (y < img.height) : (y += a.y_step) {
            var x: usize = a.x_shift;
            if (x >= img.width) break;
            try raw.append(gpa, 0);
            while (x < img.width) : (x += a.x_step) try raw.appendSlice(gpa, img.data[(y * img.width + x) * 3 ..][0..3]);
        }
    }
    const shape: Image = .{ .width = 13, .height = 11, .depth = 8, .color = .{ .kind = .rgb }, .interlaced = true, .data = &.{} };
    try testing.expectEqual(shape.rawDataSize(), raw.items.len);
    const idat = (try zlibAlloc(6, raw.items, null)).?;
    defer gpa.free(idat);
    var w: Writer = .{};
    defer w.list.deinit(gpa);
    try w.list.appendSlice(gpa, signature);
    var ihdr: [13]u8 = .{ 0, 0, 0, 13, 0, 0, 0, 11, 8, 2, 0, 0, 1 };
    try w.chunk("IHDR", &.{&ihdr});
    try w.chunk("IDAT", &.{idat});
    try w.chunk("IEND", &.{});
    const out = try optimize(w.list.items, .{ .force = true }, &msg);
    defer gpa.free(out);
    try testing.expectEqual(@as(u8, 0), out[28]);
    try expectSamePixels(plain, out);
    try expectSamePixels(w.list.items, out);
}

test "optimize: the Bigrams heuristic does not depend on earlier images" {
    var prng = std.Random.DefaultPrng.init(3);
    const a_data = try gpa.alloc(u8, 40 * 30 * 3);
    defer gpa.free(a_data);
    prng.random().bytes(a_data);
    const b_data = try gpa.alloc(u8, 40 * 30 * 3);
    defer gpa.free(b_data);
    for (b_data, 0..) |*v, i| v.* = @truncate(i / 7);
    const a: Image = .{ .width = 40, .height = 30, .depth = 8, .color = .{ .kind = .rgb }, .interlaced = false, .data = a_data };
    const b: Image = .{ .width = 40, .height = 30, .depth = 8, .color = .{ .kind = .rgb }, .interlaced = false, .data = b_data };
    var fresh = try Scratch.init(maxLineLen(&b));
    defer fresh.deinit();
    var reused = try Scratch.init(maxLineLen(&b));
    defer reused.deinit();
    const out1 = try gpa.alloc(u8, b.rawDataSize());
    defer gpa.free(out1);
    const out2 = try gpa.alloc(u8, b.rawDataSize());
    defer gpa.free(out2);
    var used: [64]u8 = undefined;
    _ = filterImage(&a, .{ .strategy = .bigrams }, out2, &used, &reused);
    _ = filterImage(&b, .{ .strategy = .bigrams }, out1, &used, &fresh);
    _ = filterImage(&b, .{ .strategy = .bigrams }, out2, &used, &reused);
    try testing.expectEqualSlices(u8, out1, out2);
}
