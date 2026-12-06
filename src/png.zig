//! PNG decoder and encoder. The zlib streams go through libdeflate (whole
//! buffer at once: a PNG's decompressed size is known from its header);
//! filtering, interlacing and pixel-format expansion are done here.
//!
//! Decoding follows image-rs (the `png` crate with `Transformations::EXPAND`):
//! low bit depths expand to 8 bits, palettes to RGB(A), `tRNS` adds an alpha
//! channel, 16-bit samples come out native-endian. Only the default image of
//! an APNG is decoded.

const std = @import("std");
const image = @import("image.zig");
const codecs = @import("codecs.zig");
const simd = @import("simd.zig");
const Image = image.Image;
const ColorType = image.ColorType;
const deflate = codecs.deflate;
const fdeflate = @import("fdeflate.zig");

pub const signature = "\x89PNG\r\n\x1a\n";

pub const Error = error{ DecodeFailed, OutOfMemory, ImageTooLarge };

/// PNG color type codes.
const PngColor = enum(u8) { gray = 0, rgb = 2, palette = 3, gray_alpha = 4, rgba = 6, _ };

const Header = struct {
    width: u32,
    height: u32,
    depth: u8,
    color: PngColor,
    interlaced: bool,

    fn channels(h: Header) u8 {
        return switch (h.color) {
            .gray, .palette => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
            _ => unreachable,
        };
    }

    /// Bytes per complete pixel, at least 1 (the filter unit).
    fn filterBpp(h: Header) usize {
        return @max(1, (@as(usize, h.channels()) * h.depth) / 8);
    }

    fn rowBytes(h: Header, width: u32) usize {
        return (@as(usize, width) * h.channels() * h.depth + 7) / 8;
    }
};

/// The color type an image decodes to.
fn outputColor(h: Header, has_trns: bool) ColorType {
    const wide = h.depth == 16;
    return switch (h.color) {
        .gray => if (has_trns) (if (wide) .La16 else .La8) else (if (wide) .L16 else .L8),
        .gray_alpha => if (wide) .La16 else .La8,
        .rgb => if (has_trns) (if (wide) .Rgba16 else .Rgba8) else (if (wide) .Rgb16 else .Rgb8),
        .rgba => if (wide) .Rgba16 else .Rgba8,
        .palette => if (has_trns) .Rgba8 else .Rgb8,
        _ => unreachable,
    };
}

pub const Info = struct { width: u32, height: u32, color: ColorType };

/// Reads the header (and whether a `tRNS` chunk precedes the image data)
/// without decompressing anything.
pub fn info(data: []const u8, msg: *codecs.Message) Error!Info {
    var r = try Reader.init(data, msg);
    var has_trns = false;
    while (try r.next()) |chunk| {
        if (std.mem.eql(u8, &chunk.kind, "tRNS")) has_trns = true;
        if (std.mem.eql(u8, &chunk.kind, "IDAT") or std.mem.eql(u8, &chunk.kind, "IEND")) break;
    }
    return .{ .width = r.header.width, .height = r.header.height, .color = outputColor(r.header, has_trns) };
}

const Chunk = struct { kind: [4]u8, data: []const u8 };

const Reader = struct {
    buf: []const u8,
    pos: usize,
    header: Header,
    msg: *codecs.Message,

    fn fail(msg: *codecs.Message, comptime fmt: []const u8, args: anytype) Error {
        msg.set(fmt, args);
        return error.DecodeFailed;
    }

    fn init(data: []const u8, msg: *codecs.Message) Error!Reader {
        if (!std.mem.startsWith(u8, data, signature)) return fail(msg, "Format error decoding Png: invalid PNG signature", .{});
        var r: Reader = .{ .buf = data, .pos = signature.len, .header = undefined, .msg = msg };
        const first = (try r.next()) orelse return fail(msg, "unexpected end of file", .{});
        if (!std.mem.eql(u8, &first.kind, "IHDR") or first.data.len != 13) return fail(msg, "Format error decoding Png: missing IHDR", .{});
        const d = first.data;
        const h: Header = .{
            .width = std.mem.readInt(u32, d[0..4], .big),
            .height = std.mem.readInt(u32, d[4..8], .big),
            .depth = d[8],
            .color = @enumFromInt(d[9]),
            .interlaced = d[12] == 1,
        };
        const depth_ok = switch (h.color) {
            .gray => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8 or h.depth == 16,
            .palette => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8,
            .rgb, .gray_alpha, .rgba => h.depth == 8 or h.depth == 16,
            _ => false,
        };
        if (!depth_ok) return fail(msg, "Format error decoding Png: invalid color type {d} / bit depth {d}", .{ d[9], h.depth });
        if (h.width == 0 or h.height == 0) return fail(msg, "Format error decoding Png: invalid image dimensions {d}x{d}", .{ h.width, h.height });
        if (d[10] != 0 or d[11] != 0 or d[12] > 1) return fail(msg, "Format error decoding Png: unknown compression, filter or interlace method", .{});
        r.header = h;
        return r;
    }

    fn next(r: *Reader) Error!?Chunk {
        if (r.pos == r.buf.len) return null;
        // (The png crate's short reads: an I/O error upstream.)
        if (r.buf.len - r.pos < 12) return fail(r.msg, "unexpected end of file", .{});
        const len = std.mem.readInt(u32, r.buf[r.pos..][0..4], .big);
        const kind = r.buf[r.pos + 4 ..][0..4].*;
        if (len > r.buf.len - r.pos - 12) return fail(r.msg, "unexpected end of file", .{});
        const data = r.buf[r.pos + 8 ..][0..len];
        r.pos += 12 + len;
        return .{ .kind = kind, .data = data };
    }
};

/// Adam7 passes: x start, y start, x step, y step.
const adam7 = [7][4]u8{ .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 }, .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 } };

fn passSize(h: Header, pass: usize) [2]u32 {
    const p = adam7[pass];
    const w = if (h.width > p[0]) (h.width - p[0] + p[2] - 1) / p[2] else 0;
    const hh = if (h.height > p[1]) (h.height - p[1] + p[3] - 1) / p[3] else 0;
    return .{ w, hh };
}

pub fn decode(data: []const u8, msg: *codecs.Message) Error!Image {
    var r = try Reader.init(data, msg);
    const h = r.header;
    var palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 });
    var palette_len: usize = 0;
    var trns: ?[]const u8 = null;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(image.allocator);
    var single_idat: ?[]const u8 = null;
    var idat_count: usize = 0;
    var in_idat_run = false;
    // The png crate stops reading once it has the image data: a file cut
    // after it still decodes (and one cut inside it fails as an I/O error).
    var truncated = false;
    while (true) {
        const chunk = (r.next() catch |err| {
            if (err != error.DecodeFailed or idat_count == 0) return err;
            truncated = true;
            break;
        }) orelse break;
        const k = &chunk.kind;
        if (std.mem.eql(u8, k, "IDAT")) {
            // A run of consecutive IDATs is the image (later ones, e.g.
            // after an APNG fcTL, are ignored).
            if (idat_count > 0 and !in_idat_run) continue;
            in_idat_run = true;
            idat_count += 1;
            if (idat_count == 1) {
                single_idat = chunk.data;
            } else {
                if (idat_count == 2) try idat.appendSlice(image.allocator, single_idat.?);
                try idat.appendSlice(image.allocator, chunk.data);
            }
            continue;
        }
        in_idat_run = false;
        if (std.mem.eql(u8, k, "PLTE")) {
            palette_len = @min(256, chunk.data.len / 3);
            for (0..palette_len) |i| palette[i] = .{ chunk.data[3 * i], chunk.data[3 * i + 1], chunk.data[3 * i + 2], 255 };
        } else if (std.mem.eql(u8, k, "tRNS")) {
            if (idat_count == 0) trns = chunk.data;
        } else if (std.mem.eql(u8, k, "IEND")) {
            break;
        }
    }
    if (idat_count == 0) return Reader.fail(msg, "Format error decoding Png: no image data", .{});
    const zdata: []const u8 = if (idat_count == 1) single_idat.? else idat.items;
    if (h.color == .palette and palette_len == 0) return Reader.fail(msg, "Format error decoding Png: missing palette", .{});
    if (trns) |t| {
        switch (h.color) {
            .palette => for (t[0..@min(t.len, 256)], 0..) |a, i| {
                palette[i][3] = a;
            },
            .gray => if (t.len < 2) {
                trns = null;
            },
            .rgb => if (t.len < 6) {
                trns = null;
            },
            else => trns = null, // (not allowed with an alpha channel)
        }
    }

    // Size of the filtered (decompressed) data.
    var raw_len: u64 = 0;
    if (h.interlaced) {
        for (0..7) |pass| {
            const s = passSize(h, pass);
            if (s[0] == 0 or s[1] == 0) continue;
            raw_len += @as(u64, s[1]) * (1 + h.rowBytes(s[0]));
        }
    } else {
        raw_len = @as(u64, h.height) * (1 + h.rowBytes(h.width));
    }
    const out_color = outputColor(h, trns != null);
    _ = try image.byteSize(h.width, h.height, out_color);
    if (raw_len > image.max_bytes) return error.ImageTooLarge;

    const raw = try image.allocator.alloc(u8, @intCast(raw_len));
    defer image.allocator.free(raw);
    {
        const d = deflate.libdeflate_alloc_decompressor() orelse return error.OutOfMemory;
        defer deflate.libdeflate_free_decompressor(d);
        var actual: usize = 0;
        const res = deflate.libdeflate_zlib_decompress(d, zdata.ptr, zdata.len, raw.ptr, raw.len, &actual);
        switch (res) {
            .success => {},
            // More data than the image needs: what we have is enough.
            .insufficient_space => {},
            .short_output => return Reader.fail(msg, "{s}", .{if (truncated) "unexpected end of file" else "Format error decoding Png: image data is truncated"}),
            else => return Reader.fail(msg, "{s}", .{if (truncated) "unexpected end of file" else "Format error decoding Png: corrupt deflate stream"}),
        }
    }

    var out = try Image.init(h.width, h.height, out_color);
    errdefer out.deinit();
    const ctx: Expand = .{ .h = h, .palette = &palette, .trns = trns, .out = &out };
    if (!h.interlaced) {
        try unfilterAll(raw, h, h.width, h.height, msg);
        ctx.rows(raw, h.width, h.height, 0, 0, 1, 1);
    } else {
        var offset: usize = 0;
        for (0..7) |pass| {
            const s = passSize(h, pass);
            if (s[0] == 0 or s[1] == 0) continue;
            const len = s[1] * (1 + h.rowBytes(s[0]));
            const part = raw[offset..][0..len];
            offset += len;
            try unfilterAll(part, h, s[0], s[1], msg);
            const p = adam7[pass];
            ctx.rows(part, s[0], s[1], p[0], p[1], p[2], p[3]);
        }
    }
    return out;
}

/// Undoes the row filters in place (each row keeps its filter byte).
fn unfilterAll(raw: []u8, h: Header, width: u32, height: u32, msg: *codecs.Message) Error!void {
    const bpp = h.filterBpp();
    const stride = 1 + h.rowBytes(width);
    var prev: ?[]u8 = null;
    for (0..height) |y| {
        const row = raw[y * stride + 1 ..][0 .. stride - 1];
        const ft = raw[y * stride];
        switch (ft) {
            0 => {},
            1 => unfilterSub(row, bpp),
            2 => if (prev) |p| unfilterUp(row, p),
            3 => unfilterAvg(row, prev, bpp),
            4 => unfilterPaeth(row, prev, bpp),
            else => return Reader.fail(msg, "Format error decoding Png: unknown filter method {d}", .{ft}),
        }
        prev = row;
    }
}

fn unfilterSub(row: []u8, bpp: usize) void {
    var i: usize = bpp;
    while (i < row.len) : (i += 1) row[i] +%= row[i - bpp];
}

fn unfilterUp(row: []u8, prev: []const u8) void {
    const V = @Vector(32, u8);
    var i: usize = 0;
    while (i + 32 <= row.len) : (i += 32) {
        const a: V = row[i..][0..32].*;
        const b: V = prev[i..][0..32].*;
        row[i..][0..32].* = a +% b;
    }
    while (i < row.len) : (i += 1) row[i] +%= prev[i];
}

fn unfilterAvg(row: []u8, prev: ?[]const u8, bpp: usize) void {
    if (prev) |p| {
        for (0..@min(bpp, row.len)) |i| row[i] +%= p[i] >> 1;
        var i: usize = bpp;
        while (i < row.len) : (i += 1) row[i] +%= @intCast((@as(u16, row[i - bpp]) + p[i]) >> 1);
    } else {
        var i: usize = bpp;
        while (i < row.len) : (i += 1) row[i] +%= row[i - bpp] >> 1;
    }
}

inline fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn unfilterPaeth(row: []u8, prev: ?[]const u8, bpp: usize) void {
    const p = prev orelse return unfilterSub(row, bpp);
    for (0..@min(bpp, row.len)) |i| row[i] +%= p[i];
    switch (bpp) {
        inline 3, 4, 6, 8 => |n| paethVec(n, row, p),
        else => {
            var i: usize = bpp;
            while (i < row.len) : (i += 1) row[i] +%= paeth(row[i - bpp], p[i], p[i - bpp]);
        },
    }
}

/// Paeth over whole pixels: the channels of a pixel are independent, so
/// they are predicted together in one vector.
fn paethVec(comptime n: usize, row: []u8, prev: []const u8) void {
    const V = @Vector(n, i16);
    var a: V = @as(@Vector(n, u8), row[0..n].*);
    var c: V = @as(@Vector(n, u8), prev[0..n].*);
    var i: usize = n;
    while (i + n <= row.len) : (i += n) {
        const b: V = @as(@Vector(n, u8), prev[i..][0..n].*);
        const x: V = @as(@Vector(n, u8), row[i..][0..n].*);
        const pa = @abs(b - c);
        const pb = @abs(a - c);
        const pc = @abs(a + b - c - c);
        const pred = @select(i16, (pa <= pb) & (pa <= pc), a, @select(i16, pb <= pc, b, c));
        const v: V = (x + pred) & @as(V, @splat(0xff));
        row[i..][0..n].* = @as(@Vector(n, u8), @intCast(v));
        a = v;
        c = b;
    }
}

const Expand = struct {
    h: Header,
    palette: *const [256][4]u8,
    trns: ?[]const u8,
    out: *Image,

    /// Converts unfiltered rows (one pass of `w` x `hh` pixels, placed at
    /// x0 + i*dx, y0 + j*dy) into the output image.
    fn rows(e: Expand, raw: []const u8, w: u32, hh: u32, x0: u32, y0: u32, dx: u32, dy: u32) void {
        const h = e.h;
        const stride = 1 + h.rowBytes(w);
        const out_bpp = e.out.color.bytesPerPixel();
        const out_stride = e.out.stride();
        const full = dx == 1 and dy == 1;
        for (0..hh) |j| {
            const src = raw[j * stride + 1 ..][0 .. stride - 1];
            const y = y0 + j * dy;
            const dst_row = e.out.data[y * out_stride ..][0..out_stride];
            if (full and h.depth == 8 and e.trns == null and h.color != .palette) {
                @memcpy(dst_row, src);
                continue;
            }
            if (full and h.depth == 16 and e.trns == null) {
                swap16(dst_row, src);
                continue;
            }
            for (0..w) |i| {
                const x = x0 + i * dx;
                e.pixel(src, i, dst_row[x * out_bpp ..][0..out_bpp]);
            }
        }
    }

    fn sampleAt(src: []const u8, depth: u8, index: usize) u16 {
        return switch (depth) {
            8 => src[index],
            16 => std.mem.readInt(u16, src[index * 2 ..][0..2], .big),
            else => blk: {
                const bit = index * depth;
                const byte = src[bit / 8];
                const shift: u3 = @intCast(8 - depth - (bit % 8));
                break :blk (byte >> shift) & ((@as(u8, 1) << @intCast(depth)) - 1);
            },
        };
    }

    fn pixel(e: Expand, src: []const u8, i: usize, dst: []u8) void {
        const h = e.h;
        const ch = h.channels();
        switch (h.color) {
            .palette => {
                const idx = sampleAt(src, h.depth, i);
                const p = e.palette[idx];
                @memcpy(dst, p[0..dst.len]);
            },
            .gray => {
                const v = sampleAt(src, h.depth, i);
                const alpha_off = blk: {
                    if (e.trns) |t| break :blk std.mem.readInt(u16, t[0..2], .big) != v;
                    break :blk true;
                };
                if (h.depth == 16) {
                    writeNative(dst[0..2], v);
                    if (e.trns != null) writeNative(dst[2..4], if (alpha_off) 0xffff else 0);
                } else {
                    const scale: u16 = switch (h.depth) {
                        1 => 255,
                        2 => 85,
                        4 => 17,
                        else => 1,
                    };
                    dst[0] = @intCast(v * scale);
                    if (e.trns != null) dst[1] = if (alpha_off) 255 else 0;
                }
            },
            else => {
                // 8/16-bit truecolor (with tRNS) or gray+alpha.
                var opaque_px = true;
                if (e.trns) |t| {
                    opaque_px = false;
                    for (0..3) |c| {
                        if (std.mem.readInt(u16, t[c * 2 ..][0..2], .big) != sampleAt(src, h.depth, i * ch + c)) opaque_px = true;
                    }
                }
                for (0..ch) |c| {
                    const v = sampleAt(src, h.depth, i * ch + c);
                    if (h.depth == 16) writeNative(dst[c * 2 ..][0..2], v) else dst[c] = @intCast(v);
                }
                if (e.trns != null) {
                    if (h.depth == 16) writeNative(dst[6..8], if (opaque_px) 0xffff else 0) else dst[3] = if (opaque_px) 255 else 0;
                }
            },
        }
    }
};

inline fn writeNative(dst: *[2]u8, v: u16) void {
    std.mem.writeInt(u16, dst, v, .native);
}

/// Big-endian (PNG) to native 16-bit samples, or back: a byte swap either
/// way on little-endian hosts.
fn swap16(dst: []u8, src: []const u8) void {
    if (@import("builtin").cpu.arch.endian() == .big) return @memcpy(dst, src);
    const V = @Vector(32, u8);
    const mask = comptime blk: {
        var m: [32]i32 = undefined;
        for (0..32) |k| m[k] = @intCast(k ^ 1);
        break :blk m;
    };
    var i: usize = 0;
    while (i + 32 <= src.len) : (i += 32) {
        const v: V = src[i..][0..32].*;
        dst[i..][0..32].* = @shuffle(u8, v, undefined, mask);
    }
    while (i + 1 < src.len) : (i += 2) {
        dst[i] = src[i + 1];
        dst[i + 1] = src[i];
    }
}

// --- encoder ------------------------------------------------------------------

pub const Compression = enum { default, fast, best };
pub const Filter = enum { none, sub, up, avg, paeth, adaptive };

fn level(c: Compression) c_int {
    return switch (c) {
        .fast => 1,
        .default => 6,
        .best => 9,
    };
}

pub const EncodeError = error{ EncodeFailed, OutOfMemory };

/// Encodes `img` (8/16-bit gray, gray+alpha, RGB or RGBA). The result is
/// malloc'd.
pub fn encode(img: Image, compression: Compression, filter: Filter, msg: *codecs.Message) EncodeError![]u8 {
    const color: u8, const depth: u8 = switch (img.color) {
        .L8 => .{ 0, 8 },
        .La8 => .{ 4, 8 },
        .Rgb8 => .{ 2, 8 },
        .Rgba8 => .{ 6, 8 },
        .L16 => .{ 0, 16 },
        .La16 => .{ 4, 16 },
        .Rgb16 => .{ 2, 16 },
        .Rgba16 => .{ 6, 16 },
        .Rgb32F, .Rgba32F => {
            msg.set("The encoder or decoder for Png does not support the color type `{s}`", .{@tagName(img.color)});
            return error.EncodeFailed;
        },
    };
    if (img.width == 0 or img.height == 0) {
        msg.set("Format error encoding Png: invalid image dimensions {d}x{d}", .{ img.width, img.height });
        return error.EncodeFailed;
    }
    const stride = img.stride();
    const bpp = img.color.bytesPerPixel();
    const filtered_len = (stride + 1) * img.height;
    const filtered = try image.allocator.alloc(u8, filtered_len);
    defer image.allocator.free(filtered);

    // 16-bit samples go out big-endian.
    var be_rows: []u8 = &.{};
    defer if (be_rows.len > 0) image.allocator.free(be_rows);
    var src = img.data;
    if (depth == 16 and @import("builtin").cpu.arch.endian() == .little) {
        be_rows = try image.allocator.alloc(u8, img.data.len);
        swap16(be_rows, img.data);
        src = be_rows;
    }

    if (compression == .fast) return encodeFast(img, src, color, depth, filter);

    var scratch: [5][]u8 = undefined;
    var scratch_buf: []u8 = &.{};
    defer if (scratch_buf.len > 0) image.allocator.free(scratch_buf);
    if (filter == .adaptive) {
        scratch_buf = try image.allocator.alloc(u8, stride * 5);
        for (0..5) |k| scratch[k] = scratch_buf[k * stride ..][0..stride];
    }
    // The row above the first one.
    const zeros = try image.allocator.alloc(u8, stride);
    defer image.allocator.free(zeros);
    @memset(zeros, 0);

    for (0..img.height) |y| {
        const row = src[y * stride ..][0..stride];
        const prev = if (y > 0) src[(y - 1) * stride ..][0..stride] else zeros;
        const out = filtered[y * (stride + 1) ..][0 .. stride + 1];
        switch (filter) {
            .adaptive => {
                // The png crate's heuristic: the filter whose output has
                // the smallest sum of absolute (signed) values.
                var best: usize = 0;
                var best_sum: u64 = std.math.maxInt(u64);
                for (0..5) |k| {
                    filterRow(@intCast(k), scratch[k], row, prev, bpp);
                    const s = sumAbs(scratch[k]);
                    if (s < best_sum) {
                        best_sum = s;
                        best = k;
                    }
                }
                out[0] = @intCast(best);
                @memcpy(out[1..], scratch[best]);
            },
            else => {
                const k: u8 = @intFromEnum(filter);
                out[0] = k;
                filterRow(k, out[1..], row, prev, bpp);
            },
        }
    }

    const comp = deflate.libdeflate_alloc_compressor(level(compression)) orelse return error.OutOfMemory;
    defer deflate.libdeflate_free_compressor(comp);
    // Inside a long match (transparent or flat areas), index only the
    // last 48 positions: 2-3x faster on such images, about the same size
    // (the output is this port's own anyway; oxipng keeps libdeflate's
    // exact behaviour).
    deflate.libdeflate_nzi_set_sparse_insertion(comp, 48);
    const bound = deflate.libdeflate_zlib_compress_bound(comp, filtered_len);

    // signature + IHDR (25) + IDAT header/crc (12) + IEND (12)
    const total_max = signature.len + 25 + 12 + bound + 12;
    const buf = try image.allocator.alloc(u8, total_max);
    errdefer image.allocator.free(buf);
    var pos: usize = 0;
    @memcpy(buf[0..signature.len], signature);
    pos += signature.len;

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.height, .big);
    ihdr[8] = depth;
    ihdr[9] = color;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    pos += writeChunk(buf[pos..], "IHDR", &ihdr);

    const zlen = deflate.libdeflate_zlib_compress(comp, filtered.ptr, filtered_len, buf[pos + 8 ..].ptr, bound);
    if (zlen == 0) {
        msg.set("Format error encoding Png: compression failed", .{});
        return error.EncodeFailed;
    }
    pos += finishChunk(buf[pos..], "IDAT", zlen);
    pos += writeChunk(buf[pos..], "IEND", &.{});
    return image.allocator.realloc(buf, pos) catch buf[0..pos];
}

/// `Compression.fast`: the png crate's (0.18) `Compression::Fast`, as
/// upstream encodes it: each row filtered (its adaptive heuristic tries
/// Up, Sub, Avg and Paeth, the last of the smallest sums winning) and
/// compressed by fdeflate as it goes; stored blocks of the unfiltered rows
/// when that would be smaller. Byte-identical to upstream's output.
fn encodeFast(img: Image, src: []const u8, color: u8, depth: u8, filter: Filter) EncodeError![]u8 {
    const stride = img.stride();
    const bpp = img.color.bytesPerPixel();
    const height: usize = img.height;
    const raw_len = (stride + 1) * height;
    const zmax = @max(fdeflate.bound(raw_len, height), fdeflate.storedCapacity(raw_len));
    const buf = try image.allocator.alloc(u8, signature.len + 25 + 12 + zmax + 12);
    errdefer image.allocator.free(buf);
    var pos: usize = 0;
    @memcpy(buf[0..signature.len], signature);
    pos += signature.len;
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.height, .big);
    ihdr[8..13].* = .{ depth, color, 0, 0, 0 };
    pos += writeChunk(buf[pos..], "IHDR", &ihdr);

    // Five rows: the filter outputs (with the filter byte in front) and the
    // row above the first one.
    const work = try image.allocator.alloc(u8, (stride + 1) * 4 + stride);
    defer image.allocator.free(work);
    var rows: [4][]u8 = undefined;
    for (0..4) |k| rows[k] = work[k * (stride + 1) ..][0 .. stride + 1];
    const zeros = work[4 * (stride + 1) ..][0..stride];
    @memset(zeros, 0);

    const zout = buf[pos + 8 ..][0..zmax];
    var comp = fdeflate.Compressor.init(zout);
    for (0..height) |y| {
        const row = src[y * stride ..][0..stride];
        const prev = if (y > 0) src[(y - 1) * stride ..][0..stride] else zeros;
        const out = switch (filter) {
            .adaptive => blk: {
                const order = [4]u8{ 2, 1, 3, 4 };
                var best: usize = 0;
                var best_sum: u64 = std.math.maxInt(u64);
                for (order, 0..) |kind, k| {
                    filterRow(kind, rows[k][1..], row, prev, bpp);
                    rows[k][0] = kind;
                    const sum = sumAbs(rows[k][1..]);
                    if (sum <= best_sum) {
                        best_sum = sum;
                        best = k;
                        if (sum == 0) break;
                    }
                }
                break :blk rows[best];
            },
            else => blk: {
                const kind: u8 = @intFromEnum(filter);
                rows[0][0] = kind;
                filterRow(kind, rows[0][1..], row, prev, bpp);
                break :blk rows[0];
            },
        };
        comp.writeData(out);
    }
    var zlen = comp.finish();
    if (zlen > fdeflate.storedSize(raw_len)) zlen = fdeflate.storeRows(zout, src, stride, height);

    pos += finishChunk(buf[pos..], "IDAT", zlen);
    pos += writeChunk(buf[pos..], "IEND", &.{});
    return image.allocator.realloc(buf, pos) catch buf[0..pos];
}

fn writeChunk(dst: []u8, kind: *const [4]u8, data: []const u8) usize {
    @memcpy(dst[8..][0..data.len], data);
    return finishChunk(dst, kind, data.len);
}

/// Writes length, type and CRC around `len` bytes already at `dst[8..]`.
fn finishChunk(dst: []u8, kind: *const [4]u8, len: usize) usize {
    std.mem.writeInt(u32, dst[0..4], @intCast(len), .big);
    @memcpy(dst[4..8], kind);
    const crc = deflate.libdeflate_crc32(0, dst[4..].ptr, len + 4);
    std.mem.writeInt(u32, dst[8 + len ..][0..4], crc, .big);
    return 12 + len;
}

fn sumAbs(row: []const u8) u64 {
    var sum: u64 = 0;
    const V = @Vector(32, i8);
    var i: usize = 0;
    var acc: @Vector(32, u32) = @splat(0);
    while (i + 32 <= row.len) : (i += 32) {
        const v: V = @bitCast(@as(@Vector(32, u8), row[i..][0..32].*));
        acc += @as(@Vector(32, u32), @abs(v));
    }
    sum += @reduce(.Add, acc);
    while (i < row.len) : (i += 1) sum += @abs(@as(i8, @bitCast(row[i])));
    return sum;
}

/// The arguments of the dispatched row filter (`simd.Kernels.png_filter`).
pub const FilterArgs = extern struct {
    kind: u32,
    out: [*]u8,
    row: [*]const u8,
    /// The previous row (zeros for the first one).
    prev: [*]const u8,
    len: usize,
    bpp: usize,
};

/// PNG filter `kind` (0-4) of `row` into `out`; `prev` is the previous
/// row, zeros for the first. Shared with oxipng.
pub fn filterRow(kind: u8, out: []u8, row: []const u8, prev: []const u8, bpp: usize) void {
    const args: FilterArgs = .{ .kind = kind, .out = out.ptr, .row = row.ptr, .prev = prev.ptr, .len = row.len, .bpp = bpp };
    simd.get().png_filter(&args);
}

/// The row filter (`simd.Kernels.png_filter`): every byte depends only on
/// the unfiltered rows, so all five filters are computed a vector at a
/// time.
pub fn filterRowC(args: *const FilterArgs) callconv(.c) void {
    const n = args.len;
    const bpp = @min(args.bpp, n);
    const out = args.out[0..n];
    const row = args.row[0..n];
    const prev = args.prev[0..n];
    const L = simd.vector_bytes;
    const V = @Vector(L, u8);
    const W = @Vector(L, i16);
    switch (args.kind) {
        0 => @memcpy(out, row),
        1 => {
            @memcpy(out[0..bpp], row[0..bpp]);
            var i: usize = bpp;
            while (i + L <= n) : (i += L) {
                const a: V = row[i..][0..L].*;
                const b: V = row[i - bpp ..][0..L].*;
                out[i..][0..L].* = a -% b;
            }
            while (i < n) : (i += 1) out[i] = row[i] -% row[i - bpp];
        },
        2 => {
            var i: usize = 0;
            while (i + L <= n) : (i += L) {
                const a: V = row[i..][0..L].*;
                const b: V = prev[i..][0..L].*;
                out[i..][0..L].* = a -% b;
            }
            while (i < n) : (i += 1) out[i] = row[i] -% prev[i];
        },
        3 => {
            for (0..bpp) |i| out[i] = row[i] -% (prev[i] >> 1);
            var i: usize = bpp;
            while (i + L <= n) : (i += L) {
                const left: W = @as(V, row[i - bpp ..][0..L].*);
                const up: W = @as(V, prev[i..][0..L].*);
                const avg: V = @intCast((left + up) >> @splat(1));
                out[i..][0..L].* = @as(V, row[i..][0..L].*) -% avg;
            }
            while (i < n) : (i += 1) out[i] = row[i] -% @as(u8, @intCast((@as(u16, row[i - bpp]) + prev[i]) >> 1));
        },
        4 => {
            for (0..bpp) |i| out[i] = row[i] -% prev[i];
            var i: usize = bpp;
            while (i + L <= n) : (i += L) {
                const a: W = @as(V, row[i - bpp ..][0..L].*);
                const b: W = @as(V, prev[i..][0..L].*);
                const c: W = @as(V, prev[i - bpp ..][0..L].*);
                const pa = @abs(b - c);
                const pb = @abs(a - c);
                const pc = @abs(a + b - c - c);
                const pred: W = @select(i16, (pa <= pb) & (pa <= pc), a, @select(i16, pb <= pc, b, c));
                out[i..][0..L].* = @as(V, row[i..][0..L].*) -% @as(V, @intCast(pred));
            }
            while (i < n) : (i += 1) out[i] = row[i] -% paeth(row[i - bpp], prev[i], prev[i - bpp]);
        },
        else => unreachable,
    }
}

test "png round trip, all filters, 8 and 16 bit" {
    const filters = [_]Filter{ .none, .sub, .up, .avg, .paeth, .adaptive };
    const colors = [_]ColorType{ .L8, .La8, .Rgb8, .Rgba8, .L16, .Rgba16 };
    for (colors) |ct| {
        var img = try Image.init(37, 21, ct);
        defer img.deinit();
        for (img.data, 0..) |*b, i| b.* = @truncate(i *% 7 +% (i >> 5));
        for (filters) |f| {
            var msg: codecs.Message = .{};
            const enc = try encode(img, .default, f, &msg);
            defer image.allocator.free(enc);
            var dec = try decode(enc, &msg);
            defer dec.deinit();
            try std.testing.expectEqual(ct, dec.color);
            try std.testing.expectEqualSlices(u8, img.data, dec.data);
        }
    }
}

test "row filters match the scalar definitions at every level" {
    var buf: [3]*const simd.Kernels = undefined;
    const tables = simd.available(&buf);
    var prng: std.Random.DefaultPrng = .init(7);
    const rnd = prng.random();
    var row: [301]u8 = undefined;
    var prev: [301]u8 = undefined;
    var out: [301]u8 = undefined;
    var expect: [301]u8 = undefined;
    for ([_]usize{ 1, 2, 3, 4, 6, 8 }) |bpp| for ([_]usize{ 0, 1, 5, 17, 64, 100, 301 }) |n| for (0..5) |kind| {
        rnd.bytes(&row);
        rnd.bytes(&prev);
        for (0..n) |i| {
            const a: u8 = if (i >= bpp) row[i - bpp] else 0;
            const c: u8 = if (i >= bpp) prev[i - bpp] else 0;
            expect[i] = row[i] -% switch (kind) {
                0 => 0,
                1 => a,
                2 => prev[i],
                3 => @as(u8, @intCast((@as(u16, a) + prev[i]) >> 1)),
                else => paeth(a, prev[i], c),
            };
        }
        for (tables) |t| {
            @memset(&out, 0xAA);
            const args: FilterArgs = .{ .kind = @intCast(kind), .out = &out, .row = &row, .prev = &prev, .len = n, .bpp = bpp };
            t.png_filter(&args);
            try std.testing.expectEqualSlices(u8, expect[0..n], out[0..n]);
        }
    };
}
