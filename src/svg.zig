//! `Transformer.fromSvg`: upstream parses with usvg and rasterizes with
//! resvg / tiny-skia. Here the XML parser, usvg's acceptance rules and size
//! resolution, the raster size policy and the background color (svgtypes)
//! are Zig ports; lunasvg + plutovg (C++ / C, `deps/`) lay out and
//! rasterize the normalized document.

const std = @import("std");
const image = @import("image.zig");
const pipeline = @import("pipeline.zig");
const codecs = @import("codecs.zig");
pub const xml = @import("svg/xml.zig");
pub const usvg = @import("svg/usvg.zig");
pub const color = @import("svg/color.zig");

const Image = image.Image;
const Failure = pipeline.Failure;
const gpa = codecs.malloc_allocator;

// --- the C++ glue (src/c/svg.cpp) ---------------------------------------------

const Doc = opaque {};
extern fn nzi_svg_parse(data: [*]const u8, len: usize) ?*Doc;
extern fn nzi_svg_fill_bbox(doc: *Doc, x: *f32, y: *f32, w: *f32, h: *f32) c_int;
extern fn nzi_svg_render(doc: *Doc, argb: [*]u8, width: c_int, height: c_int, scale: f32) void;
extern fn nzi_svg_free(doc: *Doc) void;

extern fn libdeflate_gzip_decompress_ex(d: *codecs.deflate.Decompressor, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, actual_in: ?*usize, actual_out: ?*usize) codecs.deflate.Result;

// --- input --------------------------------------------------------------------------

fn fail(failure: *Failure, comptime fmt: []const u8, args: anytype) error{Failed} {
    failure.* = Failure.init(.GenericFailure, fmt, args);
    return error.Failed;
}

/// usvg's `decompress_svgz` (flate2's `GzDecoder`: the first gzip member,
/// CRC and size checked).
fn gunzip(arena: std.mem.Allocator, data: []const u8) ?[]u8 {
    const d = codecs.deflate.libdeflate_alloc_decompressor() orelse return null;
    defer codecs.deflate.libdeflate_free_decompressor(d);
    var cap: usize = @max(data.len * 4, 4096);
    while (true) {
        const out = arena.alloc(u8, cap) catch return null;
        var n: usize = 0;
        switch (libdeflate_gzip_decompress_ex(d, data.ptr, data.len, out.ptr, out.len, null, &n)) {
            .success => return out[0..n],
            .insufficient_space => {
                if (cap >= 1 << 31) return null;
                cap *= 4;
            },
            else => return null,
        }
    }
}

// --- the raster size ------------------------------------------------------------------

pub const Raster = struct { width: u32, height: u32, scale: f32 };

/// Upstream's size policy: the smallest power-of-two scale whose rounded
/// longer axis reaches 1000 px, and a limit of 2^28 pixels.
pub fn rasterSize(svg_width: f32, svg_height: f32, failure: *Failure) error{Failed}!Raster {
    const min_size: f32 = 1000.0;
    const max_pixels: u64 = 1 << 28;
    var scale: f32 = 1.0;
    while (std.math.isFinite(scale) and roundRust32(svg_width * scale) < min_size and roundRust32(svg_height * scale) < min_size) {
        scale *= 2.0;
    }
    const tw = roundRust64(@as(f64, svg_width) * @as(f64, scale));
    const th = roundRust64(@as(f64, svg_height) * @as(f64, scale));
    if (!(std.math.isFinite(tw) and std.math.isFinite(th)) or tw < 1.0 or th < 1.0 or
        tw > std.math.maxInt(u32) or th > std.math.maxInt(u32) or
        satMul(@intFromFloat(tw), @intFromFloat(th)) > max_pixels)
    {
        return fail(failure, "SVG raster size out of range: source {f}x{f} scaled by {f}", .{ RustF32{ .v = svg_width }, RustF32{ .v = svg_height }, RustF32{ .v = scale } });
    }
    return .{ .width = @intFromFloat(tw), .height = @intFromFloat(th), .scale = scale };
}

fn satMul(a: u64, b: u64) u64 {
    return std.math.mul(u64, a, b) catch std.math.maxInt(u64);
}

/// Rust's `f32::round` / `f64::round`: half away from zero (Zig's `@round`).
fn roundRust32(x: f32) f32 {
    return @round(x);
}
fn roundRust64(x: f64) f64 {
    return @round(x);
}

/// An `f32` printed as Rust's `Display` does: the shortest representation
/// that round-trips, without an exponent (`1e-39` prints as
/// `0.000000000000000000000000000000000000001`), and `inf`.
pub const RustF32 = struct {
    v: f32,

    pub fn format(self: RustF32, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const v = self.v;
        if (std.math.isNan(v)) return w.writeAll("NaN");
        if (std.math.isInf(v)) return w.writeAll(if (v > 0) "inf" else "-inf");
        var buf: [64]u8 = undefined;
        // Shortest digits and exponent, from the scientific form.
        const sci = std.fmt.bufPrint(&buf, "{e}", .{v}) catch unreachable;
        var s = sci;
        var negative = false;
        if (s[0] == '-') {
            negative = true;
            s = s[1..];
        }
        const e_pos = std.mem.indexOfScalar(u8, s, 'e').?;
        const exp = std.fmt.parseInt(i32, s[e_pos + 1 ..], 10) catch unreachable;
        var digits: [32]u8 = undefined;
        var nd: usize = 0;
        for (s[0..e_pos]) |c| if (c != '.') {
            digits[nd] = c;
            nd += 1;
        };
        // Trailing zeros of the mantissa are not significant.
        while (nd > 1 and digits[nd - 1] == '0') nd -= 1;
        if (negative) try w.writeByte('-');
        const point: i32 = exp + 1; // digits before the decimal point
        if (point <= 0) {
            try w.writeAll("0.");
            var i: i32 = 0;
            while (i < -point) : (i += 1) try w.writeByte('0');
            try w.writeAll(digits[0..nd]);
        } else if (point >= nd) {
            try w.writeAll(digits[0..nd]);
            var i: i32 = @intCast(nd);
            while (i < point) : (i += 1) try w.writeByte('0');
        } else {
            const p: usize = @intCast(point);
            try w.writeAll(digits[0..p]);
            try w.writeByte('.');
            try w.writeAll(digits[p..nd]);
        }
    }
};

// --- rendering ------------------------------------------------------------------------

/// Renders an SVG document (`input`: UTF-8 text, or gzip-compressed) over
/// `background` (a CSS color) into an RGBA8 image, as upstream's
/// `Transformer::from_svg`.
pub fn render(input: []const u8, background: ?[]const u8, failure: *Failure) error{Failed}!Image {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var text = input;
    if (std.mem.startsWith(u8, input, &.{ 0x1f, 0x8b })) {
        text = gunzip(arena, input) orelse return fail(failure, "provided data has a malformed GZip content", .{});
    }
    if (!std.unicode.utf8ValidateSlice(text)) return fail(failure, "provided data has not an UTF-8 encoding", .{});

    var xml_err: xml.Error = undefined;
    const doc = xml.parse(arena, text, &xml_err) catch |e| switch (e) {
        error.OutOfMemory => return outOfMemory(failure),
        error.Xml => return fail(failure, "SVG data parsing failed cause {f}", .{xml_err}),
    };
    switch (usvg.check(&doc)) {
        .ok => {},
        .no_root_node => return fail(failure, "SVG data parsing failed cause {f}", .{@as(xml.Error, .no_root_node)}),
        .nodes_limit_reached => return fail(failure, "SVG data parsing failed cause {f}", .{@as(xml.Error, .nodes_limit_reached)}),
    }
    const root = usvg.rootSvg(&doc);
    const size = usvg.resolveSize(&doc, root) orelse return fail(failure, "SVG has an invalid size", .{});

    var out: std.Io.Writer.Allocating = .init(arena);
    usvg.serialize(&doc, root, .{ .size = if (size.from_bbox) null else size, .allocator = arena }, &out.writer) catch return outOfMemory(failure);
    const normalized = out.written();

    const lunadoc = nzi_svg_parse(normalized.ptr, normalized.len) orelse
        return fail(failure, "SVG data parsing failed cause {f}", .{@as(xml.Error, .no_root_node)});
    defer nzi_svg_free(lunadoc);

    var width = size.width;
    var height = size.height;
    if (size.from_bbox) {
        var x: f32 = 0;
        var y: f32 = 0;
        var w: f32 = 0;
        var h: f32 = 0;
        if (nzi_svg_fill_bbox(lunadoc, &x, &y, &w, &h) != 0) {
            const right = x + w;
            const bottom = y + h;
            if (right > 0 and bottom > 0 and std.math.isFinite(right) and std.math.isFinite(bottom)) {
                width = right;
                height = bottom;
            }
        }
    }

    const raster = try rasterSize(width, height, failure);
    var img = Image.init(raster.width, raster.height, .Rgba8) catch
        return fail(failure, "Failed to rasterize SVG at {d}x{d}", .{ raster.width, raster.height });
    errdefer img.deinit();

    // The background (tiny-skia's `Pixmap::fill`: premultiplied in f32).
    var bg: [4]u8 = .{ 0, 0, 0, 0 };
    if (background) |b| switch (color.parse(b)) {
        .ok => |c| bg = premultiply(c),
        .err => |e| return fail(failure, "{f}", .{e}),
    };
    // plutovg's pixels: premultiplied ARGB32 in native byte order.
    const px: u32 = @as(u32, bg[3]) << 24 | @as(u32, bg[0]) << 16 | @as(u32, bg[1]) << 8 | bg[2];
    fill32(std.mem.bytesAsSlice(u32, img.data), px);

    nzi_svg_render(lunadoc, img.data.ptr, @intCast(raster.width), @intCast(raster.height), raster.scale);
    toStraightRgba(img.data);
    return img;
}

fn outOfMemory(failure: *Failure) error{Failed} {
    failure.* = Failure.outOfMemory();
    return error.Failed;
}

/// tiny-skia's `Color::premultiply().to_color_u8()` of an RGBA8 color.
fn premultiply(c: color.Color) [4]u8 {
    if (c.a == 255) return .{ c.r, c.g, c.b, 255 };
    const a: f32 = @as(f32, @floatFromInt(c.a)) / 255.0;
    var out: [4]u8 = undefined;
    for ([_]u8{ c.r, c.g, c.b }, 0..) |v, i| {
        const f = @min(1.0, (@as(f32, @floatFromInt(v)) / 255.0) * a);
        out[i] = @intFromFloat(f * 255.0 + 0.5);
    }
    out[3] = @intFromFloat(a * 255.0 + 0.5);
    return out;
}

/// `@memset` of 32-bit pixels: a byte memset when the four bytes are equal
/// (a transparent background), else 16 pixels per store.
fn fill32(pixels: []align(1) u32, px: u32) void {
    if (px == (px & 0xff) *% 0x01010101) {
        @memset(std.mem.sliceAsBytes(pixels), @truncate(px));
        return;
    }
    const N = 16;
    const v: @Vector(N, u32) = @splat(px);
    var i: usize = 0;
    while (i + N <= pixels.len) : (i += N) pixels[i..][0..N].* = v;
    @memset(pixels[i..], px);
}

/// Premultiplied native-endian ARGB32 to straight RGBA8, with tiny-skia's
/// `demultiply` rounding.
fn toStraightRgba(data: []u8) void {
    const pixels = std.mem.bytesAsSlice(u32, data);
    var start: usize = 0;
    if (comptime @import("builtin").cpu.arch.endian() == .little) {
        // Eight pixels at a time while they are all opaque or transparent
        // (most of a picture): R and B swap places, transparent is zero.
        const N = 8;
        const V = @Vector(N, u32);
        const swap = struct {
            inline fn f(v: V) V {
                return (v & @as(V, @splat(0xff00ff00))) | ((v >> @splat(16)) & @as(V, @splat(0xff))) | ((v & @as(V, @splat(0xff))) << @splat(16));
            }
        }.f;
        while (start + N <= pixels.len) : (start += N) {
            const v: V = pixels[start..][0..N].*;
            // (the common cases first, with one reduction each)
            if (@reduce(.And, v) >= 0xff000000) {
                pixels[start..][0..N].* = swap(v);
                continue;
            }
            if (@reduce(.Or, v) < 0x01000000) {
                pixels[start..][0..N].* = @splat(0);
                continue;
            }
            const a = v >> @splat(24);
            // alpha + 1 is 256 or 1 (low byte 0 or 1) only for 255 and 0
            if (!@reduce(.And, ((a +% @as(V, @splat(1))) & @as(V, @splat(0xff))) <= @as(V, @splat(1)))) {
                toStraightRgbaScalar(data[start * 4 ..][0 .. N * 4]);
                continue;
            }
            pixels[start..][0..N].* = @select(u32, a == @as(V, @splat(0)), @as(V, @splat(0)), swap(v));
        }
    }
    toStraightRgbaScalar(data[start * 4 ..]);
}

fn toStraightRgbaScalar(data: []u8) void {
    for (std.mem.bytesAsSlice(u32, data), 0..) |p, i| {
        const a: u8 = @truncate(p >> 24);
        var r: u8 = @truncate(p >> 16);
        var g: u8 = @truncate(p >> 8);
        var b: u8 = @truncate(p);
        if (a != 255 and a != 0) {
            const row = &demul_table[a];
            r = row[r];
            g = row[g];
            b = row[b];
        } else if (a == 0) {
            r = 0;
            g = 0;
            b = 0;
        }
        data[i * 4 ..][0..4].* = .{ r, g, b, a };
    }
}

/// `demul(v, a / 255)` for every alpha and channel (64 KB): a semi-transparent
/// picture (a gradient with stop-opacity) is three divisions per pixel otherwise.
const demul_table: [256][256]u8 = blk: {
    @setEvalBranchQuota(1_000_000);
    var t: [256][256]u8 = undefined;
    for (0..256) |a| {
        const af: f64 = @as(f64, @floatFromInt(a)) / 255.0;
        for (0..256) |v| t[a][v] = if (a == 0) 0 else demul(@intCast(v), af);
    }
    break :blk t;
};

fn demul(v: u8, a: f64) u8 {
    const x = @as(f64, @floatFromInt(v)) / a + 0.5;
    // Rust's `as u8` saturates.
    return if (x >= 255.0) 255 else @intFromFloat(x);
}

test {
    _ = xml;
    _ = usvg;
    _ = color;
}

test "RustF32" {
    var buf: [128]u8 = undefined;
    const cases = [_]struct { f32, []const u8 }{
        .{ 1.0, "1" },             .{ 0.6, "0.6" },          .{ 1e-39, "0.000000000000000000000000000000000000001" },
        .{ 2048.0, "2048" },       .{ 999.6, "999.6" },      .{ std.math.inf(f32), "inf" },
        .{ 1.5e10, "15000000000" }, .{ 0.1, "0.1" },         .{ 3.4028235e38, "340282350000000000000000000000000000000" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], try std.fmt.bufPrint(&buf, "{f}", .{RustF32{ .v = c[0] }}));
}

test "toStraightRgba: the vector path gives the scalar results" {
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    var a: [4 * 203]u8 align(4) = undefined;
    for (std.mem.bytesAsSlice(u32, &a), 0..) |*p, i| {
        // runs of opaque and transparent pixels, with some edges
        const alpha: u32 = switch ((i / 16) % 4) {
            0 => 255,
            1 => 0,
            2 => if (i % 5 == 0) r.int(u8) else 255,
            else => r.int(u8),
        };
        const c = r.int(u32) & 0xffffff;
        const ch = [3]u32{ c & 0xff, (c >> 8) & 0xff, (c >> 16) & 0xff };
        p.* = alpha << 24 | @min(ch[2], alpha) << 16 | @min(ch[1], alpha) << 8 | @min(ch[0], alpha);
    }
    var b = a;
    toStraightRgba(&a);
    toStraightRgbaScalar(&b);
    try std.testing.expectEqualSlices(u8, &b, &a);
}

test "demul_table" {
    for (1..255) |a| {
        const af: f64 = @as(f64, @floatFromInt(a)) / 255.0;
        for (0..256) |v| try std.testing.expectEqual(demul(@intCast(v), af), demul_table[a][v]);
    }
}

test "fill32" {
    var a: [37]u32 = undefined;
    for ([_]u32{ 0, 0xffffffff, 0xff336699, 0x80402010 }) |px| {
        fill32(&a, px);
        for (a) |p| try std.testing.expectEqual(px, p);
    }
}

test "rasterSize" {
    var f: Failure = .{};
    try std.testing.expectEqual(Raster{ .width = 1000, .height = 1000, .scale = 1 }, try rasterSize(999.6, 999.6, &f));
    try std.testing.expectEqual(Raster{ .width = 1024, .height = 1024, .scale = 1024 }, try rasterSize(1, 1, &f));
    try std.testing.expectError(error.Failed, rasterSize(1e-39, 1e-39, &f));
}

// --- SVG images (lunasvg calls these) ------------------------------------------------

/// An `<image>` with SVG data (usvg's `load_sub_svg`): the normalized
/// document for lunasvg (freed with `nzi_svg_free_sub`) and its size. With
/// `from_bbox`, the size is the content's bounding box, which lunasvg
/// computes. Null when usvg would not load it.
fn loadSub(data: [*]const u8, len: usize, out_len: *usize, width: *f32, height: *f32, from_bbox: *c_int) callconv(.c) ?[*]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var text = data[0..len];
    if (std.mem.startsWith(u8, text, &.{ 0x1f, 0x8b })) text = gunzip(arena, text) orelse return null;
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    var xml_err: xml.Error = undefined;
    const doc = xml.parse(arena, text, &xml_err) catch return null;
    if (usvg.check(&doc) != .ok) return null;
    const root = usvg.rootSvg(&doc);
    const size = usvg.resolveSize(&doc, root) orelse return null;

    var out: std.Io.Writer.Allocating = .init(arena);
    usvg.serialize(&doc, root, .{ .size = if (size.from_bbox) null else size }, &out.writer) catch return null;
    const written = out.written();
    const copy = gpa.alloc(u8, written.len) catch return null;
    @memcpy(copy, written);
    out_len.* = copy.len;
    width.* = size.width;
    height.* = size.height;
    from_bbox.* = @intFromBool(size.from_bbox);
    return copy.ptr;
}

fn freeSub(data: [*]u8, len: usize) callconv(.c) void {
    gpa.free(data[0..len]);
}

comptime {
    @export(&loadSub, .{ .name = "nzi_svg_load_sub", .visibility = .hidden });
    @export(&freeSub, .{ .name = "nzi_svg_free_sub", .visibility = .hidden });
}
