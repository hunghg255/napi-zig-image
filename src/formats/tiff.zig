//! TIFF: image-rs 0.25 `codecs::tiff` over the `tiff` crate 0.11. Decodes
//! the first image of classic and BigTIFF files: strips or tiles, chunky or
//! planar, uncompressed / LZW / PackBits / Deflate / JPEG / CCITT Group 4,
//! horizontal and floating-point predictors, gray (1, 8, 16 bits), RGB(A)
//! (8, 16 bits, 32-bit float) and CMYK (8, 16 bits, converted to RGB).
//! Encodes uncompressed strips, byte for byte as the `tiff` crate's encoder.
//!
//! JPEG is the crate's "new-style" compression 7 only: each strip or tile is
//! a JPEG stream, with the `JPEGTables` tag's tables in front of it, decoded
//! by mozjpeg (zune-jpeg upstream) with no color conversion, so the samples
//! come out in the photometric interpretation's space. Only RGB and gray
//! decode in the end: image-rs has no YCbCr color type, so YCbCr files (what
//! libtiff writes by default) fail as upstream's do. Old-style JPEG (6),
//! Modified Huffman (2) and Group 3 (3) fail as an unsupported compression,
//! as in the crate. Group 4 (4) goes through `fax.zig`, a port of the fax
//! crate (fax34) the `tiff` crate uses. FillOrder is ignored, as upstream
//! does.

const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const image = @import("../image.zig");
const codecs = @import("../codecs.zig");
const fax = @import("fax.zig");
const Image = image.Image;
const ColorType = image.ColorType;
const Message = codecs.Message;
const deflate = codecs.deflate;

extern fn libdeflate_zlib_decompress_ex(d: *deflate.Decompressor, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, actual_in: ?*usize, actual_out: ?*usize) deflate.Result;

// --- errors (image-rs' wrapping of `TiffError`) --------------------------------

fn formatErr(msg: *Message, comptime fmt: []const u8, args: anytype) error{DecodeFailed} {
    return util.fail(msg, "Format error decoding Tiff: format error: " ++ fmt, args);
}

fn unsupported(msg: *Message, comptime fmt: []const u8, args: anytype) error{DecodeFailed} {
    return util.fail(msg, "The decoder for Tiff does not support the format features " ++ fmt, args);
}

fn intSizeErr(msg: *Message) error{DecodeFailed} {
    return util.fail(msg, "Format error decoding Tiff: platform or format size limits exceeded", .{});
}

fn unknownColor(msg: *Message, bits: u32) error{DecodeFailed} {
    return util.fail(msg, "The encoder or decoder for Tiff does not support the color type `Unknown({d})`", .{bits});
}

// --- tags ------------------------------------------------------------------------

const Tag = enum(u16) {
    image_width = 256,
    image_length = 257,
    bits_per_sample = 258,
    compression = 259,
    photometric = 262,
    strip_offsets = 273,
    samples_per_pixel = 277,
    rows_per_strip = 278,
    strip_byte_counts = 279,
    planar_config = 284,
    predictor = 317,
    tile_width = 322,
    tile_length = 323,
    tile_offsets = 324,
    tile_byte_counts = 325,
    extra_samples = 338,
    sample_format = 339,
    jpeg_tables = 347,
    chroma_subsampling = 530,

    fn debugName(self: Tag) []const u8 {
        return switch (self) {
            .image_width => "ImageWidth",
            .image_length => "ImageLength",
            .bits_per_sample => "BitsPerSample",
            .compression => "Compression",
            .photometric => "PhotometricInterpretation",
            .strip_offsets => "StripOffsets",
            .samples_per_pixel => "SamplesPerPixel",
            .rows_per_strip => "RowsPerStrip",
            .strip_byte_counts => "StripByteCounts",
            .planar_config => "PlanarConfiguration",
            .predictor => "Predictor",
            .tile_width => "TileWidth",
            .tile_length => "TileLength",
            .tile_offsets => "TileOffsets",
            .tile_byte_counts => "TileByteCounts",
            .extra_samples => "ExtraSamples",
            .sample_format => "SampleFormat",
            .jpeg_tables => "JPEGTables",
            .chroma_subsampling => "ChromaSubsampling",
        };
    }
};

const Entry = struct {
    tag: u16,
    type: u16,
    count: u64,
    offset: [8]u8,
};

/// Field type sizes (0: unknown type, skipped when reading the IFD).
fn typeSize(t: u16) u64 {
    return switch (t) {
        1, 2, 6, 7 => 1,
        3, 8 => 2,
        4, 9, 11, 13 => 4,
        5, 10, 12, 16, 17, 18 => 8,
        else => 0,
    };
}

fn isUnsigned(t: u16) bool {
    return switch (t) {
        1, 3, 4, 7, 13, 16, 18 => true,
        else => false,
    };
}

const Photometric = enum(u16) { white_is_zero = 0, black_is_zero = 1, rgb = 2, palette = 3, mask = 4, cmyk = 5, ycbcr = 6, cielab = 8, icclab = 9, itulab = 10 };

fn photometricName(p: Photometric) []const u8 {
    return switch (p) {
        .white_is_zero => "WhiteIsZero",
        .black_is_zero => "BlackIsZero",
        .rgb => "RGB",
        .palette => "RGBPalette",
        .mask => "TransparencyMask",
        .cmyk => "CMYK",
        .ycbcr => "YCbCr",
        // (the tiff crate reports ITU Lab as CIELab)
        .cielab, .itulab => "CIELab",
        .icclab => "IccLab",
    };
}

fn compressionName(buf: []u8, c: u16) []const u8 {
    return switch (c) {
        1 => "None",
        2 => "Huffman",
        3 => "Fax3",
        4 => "Fax4",
        5 => "LZW",
        6 => "JPEG",
        7 => "ModernJPEG",
        8 => "Deflate",
        0x80B2 => "OldDeflate",
        0x8005 => "PackBits",
        0xC350 => "ZSTD",
        0xC351 => "WebP",
        else => std.fmt.bufPrint(buf, "Unknown({d})", .{c}) catch "Unknown",
    };
}

const Predictor = enum { none, horizontal, floating_point };
const SampleFormat = enum(u16) { uint = 1, int = 2, ieeefp = 3, void = 4, _ };

/// The tiff crate's `ColorType`, as far as it matters here.
const TColor = union(enum) {
    gray: u8,
    rgb: u8,
    rgba: u8,
    cmyk: u8,
    cmyka: u8,
    ycbcr: u8,
    lab: u8,
    multiband: struct { bits: u8, samples: u16 },

    fn bits(self: TColor) u8 {
        return switch (self) {
            .multiband => |m| m.bits,
            inline else => |b| b,
        };
    }

    fn numSamples(self: TColor) u16 {
        return switch (self) {
            .gray => 1,
            .rgb, .ycbcr, .lab => 3,
            .rgba, .cmyk => 4,
            .cmyka => 5,
            .multiband => |m| m.samples,
        };
    }

    fn debug(self: TColor, buf: []u8) []const u8 {
        return switch (self) {
            .gray => |b| std.fmt.bufPrint(buf, "Gray({d})", .{b}),
            .rgb => |b| std.fmt.bufPrint(buf, "RGB({d})", .{b}),
            .rgba => |b| std.fmt.bufPrint(buf, "RGBA({d})", .{b}),
            .cmyk => |b| std.fmt.bufPrint(buf, "CMYK({d})", .{b}),
            .cmyka => |b| std.fmt.bufPrint(buf, "CMYKA({d})", .{b}),
            .ycbcr => |b| std.fmt.bufPrint(buf, "YCbCr({d})", .{b}),
            .lab => |b| std.fmt.bufPrint(buf, "Lab({d})", .{b}),
            .multiband => |m| std.fmt.bufPrint(buf, "Multiband {{ bit_depth: {d}, num_samples: {d} }}", .{ m.bits, m.samples }),
        } catch "?";
    }
};

// --- IFD reading -----------------------------------------------------------------

const Reader = struct {
    data: []const u8,
    msg: *Message,
    big_endian: bool,
    bigtiff: bool,
    entries: std.ArrayList(Entry) = .empty,
    scratch: std.heap.ArenaAllocator = .init(util.alloc),

    fn deinit(self: *Reader) void {
        self.entries.deinit(util.alloc);
        self.scratch.deinit();
    }

    fn endian(self: *const Reader) std.builtin.Endian {
        return if (self.big_endian) .big else .little;
    }

    fn eof(self: *Reader) error{DecodeFailed} {
        return util.fail(self.msg, util.eof_msg, .{});
    }

    fn int(self: *Reader, comptime T: type, pos: u64) error{DecodeFailed}!T {
        if (pos > self.data.len or self.data.len - pos < @sizeOf(T)) return self.eof();
        const p: usize = @intCast(pos);
        return std.mem.readInt(T, self.data[p..][0..@sizeOf(T)], self.endian());
    }

    fn readIfd(self: *Reader, offset: u64) util.DecodeError!void {
        var pos = offset;
        const n: u64 = if (self.bigtiff) try self.int(u64, pos) else try self.int(u16, pos);
        pos += if (self.bigtiff) 8 else 2;
        var i: u64 = 0;
        while (i < n) : (i += 1) {
            const tag = try self.int(u16, pos);
            const ty = try self.int(u16, pos + 2);
            pos += 4;
            if (typeSize(ty) == 0) {
                // (Skipped as two u32 reads, BigTIFF included.)
                _ = try self.int(u32, pos);
                _ = try self.int(u32, pos + 4);
                pos += 8;
                continue;
            }
            var e: Entry = .{ .tag = tag, .type = ty, .count = undefined, .offset = @splat(0) };
            const field: usize = if (self.bigtiff) 8 else 4;
            e.count = if (self.bigtiff) try self.int(u64, pos) else try self.int(u32, pos);
            pos += field;
            if (pos > self.data.len or self.data.len - pos < field) return self.eof();
            @memcpy(e.offset[0..field], self.data[@intCast(pos)..][0..field]);
            pos += field;
            for (self.entries.items) |*old| {
                if (old.tag == tag) {
                    old.* = e;
                    break;
                }
            } else try self.entries.append(util.alloc, e);
        }
        _ = if (self.bigtiff) try self.int(u64, pos) else try self.int(u32, pos);
    }

    fn find(self: *const Reader, tag: Tag) ?Entry {
        for (self.entries.items) |e| if (e.tag == @backingInt(tag)) return e;
        return null;
    }

    fn has(self: *const Reader, tag: Tag) bool {
        return self.find(tag) != null;
    }

    /// The entry's values as unsigned integers (null: not an unsigned type).
    fn values(self: *Reader, e: Entry) util.DecodeError!?[]u64 {
        if (!isUnsigned(e.type)) return null;
        const size = typeSize(e.type);
        const total = std.math.mul(u64, size, e.count) catch return intSizeErr(self.msg);
        const inline_bytes: u64 = if (self.bigtiff) 8 else 4;
        const out = try self.scratch.allocator().alloc(u64, @intCast(@min(e.count, self.data.len + 1)));
        if (e.count > self.data.len) return self.eof();
        var base: ?u64 = null;
        if (total > inline_bytes) {
            base = if (self.bigtiff) std.mem.readInt(u64, e.offset[0..8], self.endian()) else std.mem.readInt(u32, e.offset[0..4], self.endian());
        }
        for (out, 0..) |*v, i| {
            const at = @as(u64, i) * size;
            v.* = if (base) |b| switch (size) {
                1 => try self.int(u8, b + at),
                2 => try self.int(u16, b + at),
                4 => try self.int(u32, b + at),
                else => try self.int(u64, b + at),
            } else switch (size) {
                1 => e.offset[@intCast(at)],
                2 => std.mem.readInt(u16, e.offset[@intCast(at)..][0..2], self.endian()),
                4 => std.mem.readInt(u32, e.offset[@intCast(at)..][0..4], self.endian()),
                else => std.mem.readInt(u64, e.offset[0..8], self.endian()),
            };
        }
        return out;
    }

    /// `into_u16` / `into_u32` of a tag's value.
    fn scalar(self: *Reader, comptime T: type, tag: Tag) util.DecodeError!?T {
        const e = self.find(tag) orelse return null;
        // A count other than 1 is a list, and IFD offsets are not u16s.
        if (e.count != 1 or (T == u16 and (e.type == 13 or e.type == 18))) return formatErr(self.msg, "tag has invalid type", .{});
        const v = (try self.values(e)) orelse return formatErr(self.msg, "tag has invalid type", .{});
        return std.math.cast(T, v[0]) orelse intSizeErr(self.msg);
    }

    fn require(self: *Reader, comptime T: type, tag: Tag) util.DecodeError!T {
        return (try self.scalar(T, tag)) orelse formatErr(self.msg, "required tag `{s}` not found", .{tag.debugName()});
    }

    /// `find_tag_uint_vec` / `into_u64_vec`.
    fn vector(self: *Reader, comptime T: type, tag: Tag) util.DecodeError!?[]T {
        const e = self.find(tag) orelse return null;
        const v = (try self.values(e)) orelse return formatErr(self.msg, "tag has invalid type", .{});
        const out = try self.scratch.allocator().alloc(T, v.len);
        for (out, v) |*o, x| o.* = std.math.cast(T, x) orelse return intSizeErr(self.msg);
        return out;
    }
};

// --- the image directory -----------------------------------------------------------

const Layout = struct {
    width: u32,
    height: u32,
    bits: u8,
    samples: u16,
    photometric_samples: u16,
    alpha_extra: bool,
    sample_format: SampleFormat,
    photometric: Photometric,
    compression: u16,
    predictor: Predictor,
    planar: bool,
    tiles: bool,
    chunk_w: u32,
    chunk_h: u32,
    offsets: []u64,
    byte_counts: []u64,
    chroma: [2]u16,
    jpeg_tables: ?[]const u8 = null,
    big_endian: bool = false,
    color: TColor = undefined,
};

fn readLayout(r: *Reader) util.DecodeError!Layout {
    const msg = r.msg;
    const width = try r.require(u32, .image_width);
    const height = try r.require(u32, .image_length);
    if (width == 0 or height == 0) return formatErr(msg, "invalid dimensions: {d}x{d}", .{ width, height });
    const photo_raw = (try r.scalar(u16, .photometric)) orelse return unsupported(msg, "unknown photometric interpretation", .{});
    const photometric = std.enums.fromInt(Photometric, photo_raw) orelse return unsupported(msg, "unknown photometric interpretation", .{});
    const compression = (try r.scalar(u16, .compression)) orelse 1;
    var jpeg_tables: ?[]const u8 = null;
    if (compression == 7) if (r.find(.jpeg_tables)) |e| {
        // (`into_u8_vec`: BYTE or UNDEFINED values, at least an SOI and an EOI.)
        if (e.type != 1 and e.type != 7) return formatErr(msg, "tag has invalid type", .{});
        const v = (try r.values(e)).?;
        if (v.len < 2) return formatErr(msg, "tag `JPEGTables` did not have the expected value type", .{});
        const bytes = try r.scratch.allocator().alloc(u8, v.len);
        for (bytes, v) |*b, x| b.* = @intCast(x);
        jpeg_tables = bytes;
    };
    const samples = (try r.scalar(u16, .samples_per_pixel)) orelse 1;
    if (samples == 0) return formatErr(msg, "samples per pixel is zero", .{});
    const extra = (try r.vector(u16, .extra_samples)) orelse &.{};
    if (extra.len > samples) return formatErr(msg, "inconsistent sizes encountered", .{});
    var sample_format: SampleFormat = .uint;
    if (try r.vector(u16, .sample_format)) |sf| {
        if (sf.len == 0) return formatErr(msg, "tag `SampleFormat` did not have the expected value type", .{});
        for (sf) |s| if (s != sf[0]) return unsupported(msg, "sample format {f} is unsupported", .{SampleFormats{ .v = sf }});
        sample_format = @fromBackingInt(@intCast(sf[0]));
    }
    const bps = (try r.vector(u8, .bits_per_sample)) orelse @constCast(&[_]u8{1});
    if (bps.len != samples and bps.len != 1) return formatErr(msg, "inconsistent sizes encountered", .{});
    for (bps) |b| if (b != bps[0] or bps[0] == 0) return unsupported(msg, "inconsistent bits per sample: {any}", .{bps});
    const predictor: Predictor = if (try r.scalar(u16, .predictor)) |p| switch (p) {
        1 => .none,
        2 => .horizontal,
        3 => .floating_point,
        else => return formatErr(msg, "unknown predictor “{d}” encountered", .{p}),
    } else .none;
    const planar = if (try r.scalar(u16, .planar_config)) |p| switch (p) {
        1 => false,
        2 => true,
        else => return formatErr(msg, "unknown planar configuration “{d}”", .{p}),
    } else false;
    var chroma: [2]u16 = .{ 2, 2 };
    if (try r.vector(u16, .chroma_subsampling)) |c| {
        if (c.len != 2) return formatErr(msg, "tag `ChromaSubsampling` with incorrect number of elements ({d}) encountered", .{c.len});
        chroma = .{ c[0], c[1] };
    }
    const planes: u32 = if (planar) samples else 1;
    var l: Layout = .{
        .width = width,
        .height = height,
        .bits = bps[0],
        .samples = samples,
        .photometric_samples = @intCast(samples - extra.len),
        .alpha_extra = extra.len > 0 and (extra[0] == 1 or extra[0] == 2),
        .sample_format = sample_format,
        .photometric = photometric,
        .compression = compression,
        .predictor = predictor,
        .planar = planar,
        .tiles = false,
        .chunk_w = width,
        .chunk_h = undefined,
        .offsets = undefined,
        .byte_counts = undefined,
        .chroma = chroma,
        .jpeg_tables = jpeg_tables,
    };
    const strips = r.has(.strip_byte_counts) and r.has(.strip_offsets) and !r.has(.tile_byte_counts) and !r.has(.tile_offsets);
    const tiles = !r.has(.strip_byte_counts) and !r.has(.strip_offsets) and r.has(.tile_byte_counts) and r.has(.tile_offsets);
    if (strips) {
        l.offsets = (try r.vector(u64, .strip_offsets)).?;
        l.byte_counts = (try r.vector(u64, .strip_byte_counts)).?;
        l.chunk_h = (try r.scalar(u32, .rows_per_strip)) orelse height;
        if (l.offsets.len != l.byte_counts.len or l.chunk_h == 0 or
            l.offsets.len != @as(u64, (height - 1) / l.chunk_h + 1) * planes)
            return formatErr(msg, "inconsistent sizes encountered", .{});
    } else if (tiles) {
        l.tiles = true;
        l.chunk_w = try r.require(u32, .tile_width);
        l.chunk_h = try r.require(u32, .tile_length);
        if (l.chunk_w == 0) return formatErr(msg, "tag `TileWidth` did not have the expected value type", .{});
        if (l.chunk_h == 0) return formatErr(msg, "tag `TileLength` did not have the expected value type", .{});
        l.offsets = (try r.vector(u64, .tile_offsets)).?;
        l.byte_counts = (try r.vector(u64, .tile_byte_counts)).?;
        const across = (@as(u64, width) + l.chunk_w - 1) / l.chunk_w;
        const down = (@as(u64, height) + l.chunk_h - 1) / l.chunk_h;
        if (l.offsets.len != l.byte_counts.len or l.offsets.len != across * down * planes)
            return formatErr(msg, "inconsistent sizes encountered", .{});
    } else {
        return formatErr(msg, "file should contain either (StripByteCounts and StripOffsets) or (TileByteCounts and TileOffsets), other combination was found", .{});
    }
    return l;
}

const SampleFormats = struct {
    v: []const u16,
    pub fn format(self: SampleFormats, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte('[');
        for (self.v, 0..) |s, i| {
            if (i > 0) try w.writeAll(", ");
            switch (s) {
                1 => try w.writeAll("Uint"),
                2 => try w.writeAll("Int"),
                3 => try w.writeAll("IEEEFP"),
                4 => try w.writeAll("Void"),
                else => try w.print("Unknown({d})", .{s}),
            }
        }
        try w.writeByte(']');
    }
};

fn interpretationErr(msg: *Message, l: *const Layout, name: []const u8) error{DecodeFailed} {
    var buf: [120]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeByte('[') catch {};
    for (0..l.samples) |i| w.print("{s}{d}", .{ if (i > 0) ", " else "", l.bits }) catch break;
    w.writeByte(']') catch {};
    return unsupported(msg, "Photometric interpretation {s} with bits per sample {s} is unsupported", .{ name, w.buffered() });
}

/// `Image::colortype`.
fn colorType(l: *const Layout, msg: *Message) error{DecodeFailed}!TColor {
    const b = l.bits;
    return switch (l.photometric) {
        .rgb => switch (l.photometric_samples) {
            3 => if (l.alpha_extra) .{ .rgba = b } else .{ .rgb = b },
            4 => .{ .rgba = b },
            else => interpretationErr(msg, l, "RGB"),
        },
        .cmyk => switch (l.photometric_samples) {
            4 => if (l.alpha_extra) .{ .cmyka = b } else .{ .cmyk = b },
            5 => .{ .cmyka = b },
            else => interpretationErr(msg, l, "CMYK"),
        },
        .ycbcr => if (l.photometric_samples == 3) .{ .ycbcr = b } else interpretationErr(msg, l, "YCbCr"),
        .black_is_zero, .white_is_zero => if (l.samples == 1) .{ .gray = b } else .{ .multiband = .{ .bits = b, .samples = l.samples } },
        .icclab => if (l.photometric_samples == 3 and l.sample_format == .uint) .{ .lab = b } else interpretationErr(msg, l, "IccLab"),
        else => interpretationErr(msg, l, photometricName(l.photometric)),
    };
}

// --- chunk decompression -------------------------------------------------------------

/// Decompresses chunk `index` into `out` (all of it, as `read_exact`).
fn readChunk(r: *Reader, l: *const Layout, index: usize, out: []u8) util.DecodeError!void {
    const msg = r.msg;
    const offset = l.offsets[index];
    const length = l.byte_counts[index];
    const rest: []const u8 = if (offset < r.data.len) r.data[@intCast(offset)..] else &.{};
    const limited = rest[0..@intCast(@min(length, rest.len))];
    switch (l.compression) {
        1 => {
            // (Uncompressed chunks are read from the file, past their byte count.)
            if (rest.len < out.len) return r.eof();
            @memcpy(out, rest[0..out.len]);
        },
        5 => try lzwDecode(limited, out, msg),
        0x8005 => try packBits(limited, out, msg),
        8, 0x80B2 => try inflate(rest, out, msg),
        7 => try readJpeg(limited, length, l.jpeg_tables, out, msg),
        4 => try readGroup4(limited, l, out, msg),
        else => {
            var buf: [24]u8 = undefined;
            return unsupported(msg, "compression method {s} is unsupported", .{compressionName(&buf, l.compression)});
        },
    }
}

/// `CompressionMethod::ModernJPEG`: the tables (less their EOI) and the
/// chunk (less its SOI) make one JPEG stream, decoded without color
/// conversion; the chunk is what that gives, read as uncompressed data.
fn readJpeg(chunk: []const u8, length: u64, tables: ?[]const u8, out: []u8, msg: *Message) util.DecodeError!void {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(util.alloc);
    var stream = chunk;
    if (tables) |t| {
        if (length < 2) return formatErr(msg, "tag `JPEGTables` did not have the expected value type", .{});
        if (chunk.len < 2) return util.fail(msg, util.eof_msg, .{});
        try joined.ensureTotalCapacityPrecise(util.alloc, t.len - 2 + chunk.len - 2);
        joined.appendSliceAssumeCapacity(t[0 .. t.len - 2]);
        joined.appendSliceAssumeCapacity(chunk[2..]);
        stream = joined.items;
    }
    const raw = codecs.jpegDecodeRaw(stream, msg) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DecodeFailed => {
            var why: [200]u8 = undefined;
            const n = @min(msg.len, why.len);
            @memcpy(why[0..n], msg.buf[0..n]);
            return formatErr(msg, "compressed data is corrupt: {s}", .{why[0..n]});
        },
    };
    defer std.c.free(raw.pixels.ptr);
    if (raw.pixels.len < out.len) return util.fail(msg, util.eof_msg, .{});
    @memcpy(out, raw.pixels[0..out.len]);
}

/// `Group4Reader`: lines of the chunk's width, at most the chunk's height
/// of them, black as 1.
fn readGroup4(chunk: []const u8, l: *const Layout, out: []u8, msg: *Message) util.DecodeError!void {
    const width = std.math.cast(u16, l.chunk_w) orelse return intSizeErr(msg);
    const height = std.math.cast(u16, l.chunk_h) orelse return intSizeErr(msg);
    var g: fax.Group4 = .init(util.alloc, chunk, width);
    defer g.deinit();
    const row_bytes = (@as(usize, width) + 7) / 8;
    const tail = try util.alloc.alloc(u8, row_bytes);
    defer util.alloc.free(tail);
    var o: usize = 0;
    var y: u16 = 0;
    while (o < out.len) : (y += 1) {
        // (The decoder's end-of-block code, or the chunk's height: a short read.)
        if (y >= height) return util.fail(msg, util.eof_msg, .{});
        const more = g.advance() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid, error.Unsupported => return util.fail(msg, "Decode Error", .{}),
        };
        if (!more) return util.fail(msg, util.eof_msg, .{});
        if (out.len - o >= row_bytes) {
            g.line(out[o..][0..row_bytes]);
            o += row_bytes;
        } else {
            g.line(tail);
            @memcpy(out[o..], tail[0 .. out.len - o]);
            o = out.len;
        }
    }
}

fn packBits(src: []const u8, out: []u8, msg: *Message) error{DecodeFailed}!void {
    var i: usize = 0;
    var o: usize = 0;
    while (o < out.len) {
        if (i >= src.len) return util.fail(msg, util.eof_msg, .{});
        const h: i8 = @bitCast(src[i]);
        i += 1;
        if (h >= 0) {
            const n = @min(@as(usize, @intCast(h)) + 1, out.len - o);
            if (src.len - i < n) {
                // (A literal cut short by the byte count.)
                return util.fail(msg, util.eof_msg, .{});
            }
            @memcpy(out[o..][0..n], src[i..][0..n]);
            i += @as(usize, @intCast(h)) + 1;
            o += n;
        } else if (h != -128) {
            if (i >= src.len) return util.fail(msg, util.eof_msg, .{});
            const v = src[i];
            i += 1;
            const n = @min(@as(usize, @intCast(1 - @as(i16, h))), out.len - o);
            @memset(out[o..][0..n], v);
            o += n;
        }
    }
}

/// `ZlibDecoder` + `read_exact`: libdeflate when the stream is well formed
/// and holds exactly the chunk; otherwise a streaming inflate that stops
/// once `out` is full, as flate2 does, so that a stream longer than the
/// chunk (or broken past it) still decodes.
fn inflate(src: []const u8, out: []u8, msg: *Message) util.DecodeError!void {
    const d = deflate.libdeflate_alloc_decompressor() orelse return error.OutOfMemory;
    defer deflate.libdeflate_free_decompressor(d);
    var got: usize = 0;
    if (libdeflate_zlib_decompress_ex(d, src.ptr, src.len, out.ptr, out.len, null, &got) == .success and got == out.len) return;

    // (miniz_oxide's zlib header checks.)
    if (src.len >= 2) {
        const cmf = src[0];
        const flg = src[1];
        if (cmf & 0x0f != 8 or cmf >> 4 > 7 or (@as(u16, cmf) << 8 | flg) % 31 != 0 or flg & 0x20 != 0)
            return util.fail(msg, "corrupt deflate stream", .{});
    }
    const window = try util.alloc.alloc(u8, std.compress.flate.max_window_len);
    defer util.alloc.free(window);
    var input: std.Io.Reader = .fixed(src);
    var z: std.compress.flate.Decompress = .init(&input, .zlib, window);
    // miniz_oxide (flate2) checks the Adler-32 when it reaches the end of the
    // stream while filling `out`; once `out` is full it stops reading.
    const n = z.reader.readSliceShort(out) catch return inflateErr(&z, msg);
    if (n == out.len) {
        // More output than the chunk: miniz stops before the footer.
        if (z.reader.peekByte()) |_| return else |err| switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => return inflateErr(&z, msg),
        }
    }
    if (std.hash.Adler32.hash(out[0..n]) != z.container_metadata.zlib.adler) return util.fail(msg, "corrupt deflate stream", .{});
    if (n < out.len) return util.fail(msg, util.eof_msg, .{});
}

fn inflateErr(z: *const std.compress.flate.Decompress, msg: *Message) error{DecodeFailed} {
    // (Input running out mid-stream: flate2 reports a short read.)
    if (z.err) |e| if (e == error.EndOfStream) return util.fail(msg, util.eof_msg, .{});
    return util.fail(msg, "corrupt deflate stream", .{});
}

/// TIFF LZW (MSB first, 9..12-bit codes, early change), stopping once `out`
/// is full.
fn lzwDecode(src: []const u8, out: []u8, msg: *Message) util.DecodeError!void {
    const clear = 256;
    const eoi = 257;
    const prefix = try util.alloc.alloc(u16, 4096);
    defer util.alloc.free(prefix);
    var suffix: [4096]u8 = undefined;
    var first: [4096]u8 = undefined;
    var lens: [4096]u16 = undefined;
    for (0..256) |i| {
        suffix[i] = @intCast(i);
        first[i] = @intCast(i);
        lens[i] = 1;
    }
    var next: u32 = 258;
    var width: u5 = 9;
    var prev: ?u16 = null;
    var bitbuf: u32 = 0;
    var nbits: u5 = 0;
    var i: usize = 0;
    var o: usize = 0;
    while (o < out.len) {
        while (nbits < width) {
            if (i >= src.len) return util.fail(msg, "no lzw end code found", .{});
            bitbuf = (bitbuf << 8) | src[i];
            i += 1;
            nbits += 8;
        }
        const code: u16 = @intCast((bitbuf >> (nbits - width)) & ((@as(u32, 1) << width) - 1));
        nbits -= width;
        bitbuf &= (@as(u32, 1) << nbits) - 1;
        if (code == clear) {
            next = 258;
            width = 9;
            prev = null;
            continue;
        }
        if (code == eoi) return util.fail(msg, util.eof_msg, .{});
        var cur = code;
        if (prev) |p| {
            if (code > next or (code == next and next >= 4096) or code == eoi) return util.fail(msg, "invalid code in LZW stream", .{});
            if (next < 4096) {
                const head = if (code < next) first[code] else first[p];
                prefix[next] = p;
                suffix[next] = head;
                first[next] = first[p];
                lens[next] = lens[p] + 1;
                next += 1;
            }
            cur = code;
        } else if (code > 255) {
            return util.fail(msg, "invalid code in LZW stream", .{});
        }
        // Emit `cur`'s string (truncated to what `out` still needs).
        const n: usize = lens[cur];
        const end = o + n;
        var k = cur;
        var pos = end;
        while (true) {
            pos -= 1;
            if (pos < out.len) out[pos] = suffix[k];
            if (lens[k] == 1) break;
            k = prefix[k];
        }
        o = @min(end, out.len);
        prev = cur;
        if (next + 1 >= (@as(u32, 1) << width) and width < 12) width += 1;
    }
}

// --- decoding --------------------------------------------------------------------

pub fn decode(data: []const u8, msg: *Message) util.DecodeError!Image {
    if (data.len < 2 or !(std.mem.eql(u8, data[0..2], "II") or std.mem.eql(u8, data[0..2], "MM")))
        return formatErr(msg, "TIFF signature not found", .{});
    var r: Reader = .{ .data = data, .msg = msg, .big_endian = data[0] == 'M', .bigtiff = false };
    defer r.deinit();
    const magic = try r.int(u16, 2);
    var first_ifd: u64 = undefined;
    switch (magic) {
        42 => first_ifd = try r.int(u32, 4),
        43 => {
            if (try r.int(u16, 4) != 8) return formatErr(msg, "TIFF signature not found", .{});
            if (try r.int(u16, 6) != 0) return formatErr(msg, "TIFF signature not found", .{});
            r.bigtiff = true;
            first_ifd = try r.int(u64, 8);
        },
        else => return formatErr(msg, "TIFF signature invalid", .{}),
    }
    try r.readIfd(first_ifd);
    var l = try readLayout(&r);
    l.big_endian = r.big_endian;
    l.color = try colorType(&l, msg);

    // image-rs' sample-format check and color mapping.
    if (try r.vector(u16, .sample_format)) |formats| {
        var cbuf: [64]u8 = undefined;
        const nbits: u8 = switch (l.color) {
            .gray, .rgb, .rgba, .cmyk => |b| b,
            .ycbcr => |b| return unsupported(msg, "Unhandled TIFF color type {s} for {d} bits", .{ l.color.debug(&cbuf), b }),
            else => return unsupported(msg, "Unhandled TIFF color type {s}", .{l.color.debug(&cbuf)}),
        };
        for (formats) |f| {
            const ok = (f == 1 and nbits <= 16) or (f == 3 and nbits == 32);
            if (!ok) return unsupported(msg, "Unhandled TIFF sample format {d} for {d} bits", .{ f, nbits });
        }
    }
    const out_color: ColorType = switch (l.color) {
        .gray => |b| switch (b) {
            1, 8 => .L8,
            16 => .L16,
            else => return unknownColor(msg, b),
        },
        .rgb => |b| switch (b) {
            8 => .Rgb8,
            16 => .Rgb16,
            32 => .Rgb32F,
            else => return unknownColor(msg, @as(u32, b) * 3),
        },
        .rgba => |b| switch (b) {
            8 => .Rgba8,
            16 => .Rgba16,
            32 => .Rgba32F,
            else => return unknownColor(msg, @as(u32, b) * 4),
        },
        .cmyk => |b| switch (b) {
            8 => .Rgb8,
            16 => .Rgb16,
            else => return unknownColor(msg, @as(u32, b) * 4),
        },
        .ycbcr => |b| return unknownColor(msg, @as(u32, b) * 3),
        .multiband => |m| return unknownColor(msg, @as(u8, @truncate(@as(u32, m.bits) * @min(m.samples, 255)))),
        else => return unknownColor(msg, 0),
    };
    const cmyk = l.color == .cmyk;
    const l1 = l.color == .gray and l.bits == 1;
    // (`ImageReader::decode` reserves the output image first.)
    var img = try util.newImage(l.width, l.height, out_color, msg);
    errdefer img.deinit();

    // `readout_for_image`.
    const bits: u64 = l.bits;
    const tiff_samples: u64 = if (l.planar) 1 else l.samples;
    const data_samples: u64 = if (l.planar) 1 else l.color.numSamples();
    const tiff_row_bytes = (l.chunk_w * bits * tiff_samples + 7) / 8;
    const chunk_row_bytes = (l.chunk_w * bits * data_samples + 7) / 8;
    const row_stride = (l.width * bits * data_samples + 7) / 8;
    const chunk_col_stride = row_stride * l.chunk_h;
    const plane_stride = row_stride * l.height;
    const chunks_across = (l.width + l.chunk_w - 1) / l.chunk_w;
    const strips_per_pixel: u64 = if (l.planar) l.samples else 1;
    const chunks_per_plane = l.offsets.len / strips_per_pixel;
    if (chunks_across > 1 and (l.chunk_w * bits * data_samples) % 8 != 0) return unsupported(msg, "tile rows are not aligned to byte boundaries", .{});
    if (l.color == .ycbcr and !(l.chroma[0] == 1 and l.chroma[1] == 1)) return unsupported(msg, "chroma subsampling of YCbCr color is unsupported", .{});
    const num_planes: u64 = l.color.numSamples() / data_samples;

    // `expand_chunk`'s checks.
    var cbuf: [64]u8 = undefined;
    switch (l.bits) {
        8, 16, 32, 64 => {},
        else => if ((l.color == .gray or l.color == .multiband) and l.bits < 8) switch (l.predictor) {
            .none => {},
            .horizontal => return unsupported(msg, "horizontal predictor for {s} is unsupported", .{l.color.debug(&cbuf)}),
            .floating_point => return unsupported(msg, "floating point predictor for {s} is unsupported", .{l.color.debug(&cbuf)}),
        } else return unsupported(msg, "color type {s} is unsupported", .{l.color.debug(&cbuf)}),
    }
    switch (l.predictor) {
        .horizontal => if (l.sample_format != .uint and l.sample_format != .int and l.sample_format != .ieeefp)
            return unsupported(msg, "horizontal predictor for {s} is unsupported", .{l.color.debug(&cbuf)}),
        .floating_point => if (l.sample_format != .ieeefp)
            return unsupported(msg, "floating point predictor for {s} is unsupported", .{l.color.debug(&cbuf)}),
        .none => {},
    }

    // image-rs' `TiffDecoder::set_limits`: the tiff crate's buffer gets what
    // is left of the limit after the output image, up to its own size; each
    // compressed chunk, what is left after that.
    const left = util.max_alloc - img.data.len;
    const native_bytes = @as(u64, l.width) * l.height * (if (cmyk) @as(u64, l.bits / 2) else out_color.bytesPerPixel());
    const intermediate_limit = left -| native_bytes;
    const total = std.math.mul(u64, plane_stride, num_planes) catch return util.fail(msg, "Memory limit exceeded", .{});
    if (total > left - intermediate_limit) return util.fail(msg, "Memory limit exceeded", .{});
    // Read straight into the output image when no conversion follows.
    const direct = num_planes == 1 and !cmyk and !l1;
    const raw = if (direct) img.data[0..@intCast(total)] else try util.alloc.alloc(u8, @intCast(total));
    defer if (!direct) util.alloc.free(raw);

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(util.alloc);
    // (u64 indices: wasm32's usize is 32 bits.)
    for (0..@as(usize, @intCast(chunks_per_plane))) |c_index| {
        const c: u64 = c_index;
        const x = c % chunks_across;
        const y = c / chunks_across;
        const buffer_offset = y * chunk_col_stride + x * chunk_row_bytes;
        for (0..@as(usize, @intCast(num_planes))) |p_index| {
            const p: u64 = p_index;
            const chunk: usize = @intCast(c + p * chunks_per_plane);
            if (l.byte_counts[chunk] > intermediate_limit) return util.fail(msg, "Memory limit exceeded", .{});
            // `chunk_data_dimensions`.
            var data_w: u64 = l.chunk_w;
            var data_h: u64 = l.chunk_h;
            if (l.tiles) {
                const down = (l.height + l.chunk_h - 1) / l.chunk_h;
                const col = chunk % chunks_across;
                const row = chunk / chunks_across;
                if (col == chunks_across - 1) data_w -= (l.chunk_w - l.width % l.chunk_w) % l.chunk_w;
                if (row % down == down - 1) data_h -= (l.chunk_h - l.height % l.chunk_h) % l.chunk_h;
            } else {
                const per_band = (l.height + l.chunk_h - 1) / l.chunk_h;
                const start = (chunk % per_band) * l.chunk_h;
                if (start > l.height) return util.fail(msg, "Format error decoding Tiff: usage error: invalid chunk index ({d}) requested", .{chunk});
                data_h = @min(data_h, l.height - start);
            }
            const data_row_bytes = (data_w * bits * data_samples + 7) / 8;
            const dst = raw[@intCast(p * plane_stride + buffer_offset)..];
            try expandChunk(&r, &l, chunk, dst, .{
                .tiff_row = @intCast(tiff_row_bytes),
                .data_row = @intCast(data_row_bytes),
                .row_stride = @intCast(row_stride),
                .rows = @intCast(data_h),
                .tiff_samples = @intCast(tiff_samples),
                .data_samples = @intCast(data_samples),
            }, &scratch);
        }
    }

    if (num_planes > 1) {
        if (cmyk) return unsupported(msg, "Planar TIFF with CMYK color type is not supported", .{});
        const ch = out_color.channels();
        const sb = out_color.sampleBytes();
        const n = img.pixelCount();
        for (0..n) |i| for (0..ch) |c| {
            @memcpy(img.data[(i * ch + c) * sb ..][0..sb], raw[@intCast(c * plane_stride + i * sb)..][0..sb]);
        };
    } else if (cmyk) {
        const n = img.pixelCount();
        if (l.bits == 8) {
            for (0..n) |i| {
                const s = raw[i * 4 ..][0..4];
                const kf = 1.0 - @as(f32, @floatFromInt(s[3])) / 255.0;
                for (0..3) |k| img.data[i * 3 + k] = satU8((255.0 - @as(f32, @floatFromInt(s[k]))) * kf);
            }
        } else {
            const src: [*]align(1) const u16 = @ptrCast(raw.ptr);
            const dst = img.samples(u16);
            for (0..n) |i| {
                const kf = 1.0 - @as(f32, @floatFromInt(src[i * 4 + 3])) / 65535.0;
                for (0..3) |k| dst[i * 3 + k] = satU16((65535.0 - @as(f32, @floatFromInt(src[i * 4 + k]))) * kf);
            }
        }
    } else if (l1) {
        const rb = (l.width + 7) / 8;
        for (0..l.height) |y| {
            const in_row = raw[y * rb ..][0..rb];
            const out_row = img.data[y * l.width ..][0..l.width];
            for (out_row, 0..) |*o, x| o.* = ((in_row[x / 8] >> @intCast(7 - x % 8)) & 1) * 255;
        }
    }
    return img;
}

fn satU8(v: f32) u8 {
    if (!(v > 0)) return 0;
    return if (v >= 255) 255 else @intFromFloat(v);
}

fn satU16(v: f32) u16 {
    if (!(v > 0)) return 0;
    return if (v >= 65535) 65535 else @intFromFloat(v);
}

const ChunkGeom = struct {
    tiff_row: usize,
    data_row: usize,
    row_stride: usize,
    rows: usize,
    tiff_samples: u16,
    data_samples: u16,
};

fn expandChunk(r: *Reader, l: *const Layout, chunk: usize, buf: []u8, g: ChunkGeom, scratch: *std.ArrayList(u8)) util.DecodeError!void {
    const msg = r.msg;
    const is_all_bits = g.tiff_samples == g.data_samples;
    const out_rows = g.row_stride == g.tiff_row;
    if (out_rows and is_all_bits) {
        const n = g.tiff_row * g.rows;
        try readChunk(r, l, chunk, buf[0..n]);
        var i: usize = 0;
        while (i < n) : (i += g.tiff_row) try fixAndPredict(buf[i..@min(i + g.tiff_row, n)], l, g.tiff_samples);
        if (l.photometric == .white_is_zero) try invert(buf[0..n], l, msg);
        return;
    }
    // The other layouts read row by row: decompress what they consume.
    const per_row = if (is_all_bits and !(g.tiff_row > g.data_row and l.predictor == .floating_point)) @min(g.data_row, g.tiff_row) else g.tiff_row;
    const need = (g.rows - 1) * g.tiff_row + per_row;
    try scratch.resize(util.alloc, need);
    try readChunk(r, l, chunk, scratch.items);
    const src = scratch.items;
    if (g.tiff_row > g.data_row and l.predictor == .floating_point) {
        const enc = try util.alloc.alloc(u8, g.tiff_row);
        defer util.alloc.free(enc);
        for (0..g.rows) |y| {
            @memcpy(enc, src[y * g.tiff_row ..][0..g.tiff_row]);
            const row = buf[y * g.row_stride ..][0..g.data_row];
            predictFloat(enc, row, l.bits, g.tiff_samples);
            if (l.photometric == .white_is_zero) try invert(row, l, msg);
        }
    } else if (is_all_bits) {
        for (0..g.rows) |y| {
            const row = buf[y * g.row_stride ..][0..g.data_row];
            @memcpy(row[0..per_row], src[y * g.tiff_row ..][0..per_row]);
            try fixAndPredict(row, l, g.tiff_samples);
            if (l.photometric == .white_is_zero) try invert(row, l, msg);
        }
    } else {
        const bpp = @as(u32, l.bits) * l.samples;
        const end_bits = @as(u32, l.bits) * g.data_samples;
        if (bpp % 8 != 0 or end_bits % 8 != 0) return interpretationErr(msg, l, photometricName(l.photometric));
        const step = bpp / 8;
        const keep = end_bits / 8;
        for (0..g.rows) |y| {
            const enc = src[y * g.tiff_row ..][0..g.tiff_row];
            const row = buf[y * g.row_stride ..][0..@min(g.row_stride, buf.len - y * g.row_stride)];
            var i: usize = 0;
            while ((i + 1) * step <= enc.len and (i + 1) * keep <= row.len) : (i += 1)
                @memcpy(row[i * keep ..][0..keep], enc[i * step ..][0..keep]);
            try fixAndPredict(row, l, g.tiff_samples);
            if (l.photometric == .white_is_zero) try invert(row, l, msg);
        }
    }
}

/// `fix_endianness_and_predict`.
fn fixAndPredict(row: []u8, l: *const Layout, samples: u16) error{DecodeFailed}!void {
    switch (l.predictor) {
        .floating_point => {
            var copy: [4096]u8 = undefined;
            const tmp = if (row.len <= copy.len) copy[0..row.len] else (util.alloc.dupe(u8, row) catch return error.DecodeFailed);
            defer if (row.len > copy.len) util.alloc.free(tmp);
            if (row.len <= copy.len) @memcpy(tmp, row);
            predictFloat(tmp, row, l.bits, samples);
        },
        else => {
            fixEndianness(row, l);
            if (l.predictor == .horizontal) hpredict(row, l.bits, samples);
        },
    }
}

fn fixEndianness(row: []u8, l: *const Layout) void {
    const native_big = builtin.cpu.arch.endian() == .big;
    if (native_big == l.big_endian) return;
    const n: usize = switch (l.bits) {
        0...8 => return,
        9...16 => 2,
        17...32 => 4,
        else => 8,
    };
    var i: usize = 0;
    while (i + n <= row.len) : (i += n) std.mem.reverse(u8, row[i..][0..n]);
}

fn hpredict(row: []u8, bits: u8, samples_u16: u16) void {
    const s: usize = samples_u16;
    switch (bits) {
        0...8 => for (s..row.len) |i| {
            row[i] +%= row[i - s];
        },
        9...16 => hpredictN(u16, row, s),
        17...32 => hpredictN(u32, row, s),
        else => hpredictN(u64, row, s),
    }
}

fn hpredictN(comptime T: type, row: []u8, s: usize) void {
    const n = @sizeOf(T);
    var i = s * n;
    while (i + n <= row.len) : (i += n) {
        const v = std.mem.readInt(T, row[i..][0..n], builtin.cpu.arch.endian());
        const p = std.mem.readInt(T, row[i - s * n ..][0..n], builtin.cpu.arch.endian());
        std.mem.writeInt(T, row[i..][0..n], v +% p, builtin.cpu.arch.endian());
    }
}

fn predictFloat(input: []u8, output: []u8, bits: u8, samples_u16: u16) void {
    const s: usize = samples_u16;
    for (s..input.len) |i| input[i] +%= input[i - s];
    const n: usize = bits / 8;
    if (n == 0) return;
    const plane = input.len / n;
    var i: usize = 0;
    while ((i + 1) * n <= output.len) : (i += 1) {
        var v: [8]u8 = undefined;
        for (0..n) |k| v[k] = input[plane * k + i];
        // (Big-endian byte planes, stored native-endian.)
        if (builtin.cpu.arch.endian() == .little) std.mem.reverse(u8, v[0..n]);
        @memcpy(output[i * n ..][0..n], v[0..n]);
    }
}

fn invert(buf: []u8, l: *const Layout, msg: *Message) error{DecodeFailed}!void {
    switch (l.color) {
        .gray => |b| switch (l.sample_format) {
            .uint => switch (b) {
                1, 2, 4, 8 => for (buf) |*x| {
                    x.* = ~x.*;
                },
                16 => for (std.mem.bytesAsSlice(u16, buf)) |*x| {
                    x.* = 0xffff - x.*;
                },
                32 => for (std.mem.bytesAsSlice(u32, buf)) |*x| {
                    x.* = 0xffff_ffff - x.*;
                },
                64 => for (std.mem.bytesAsSlice(u64, buf)) |*x| {
                    x.* = 0xffff_ffff_ffff_ffff - x.*;
                },
                else => return unsupported(msg, "unknown photometric interpretation", .{}),
            },
            .ieeefp => switch (b) {
                32 => for (std.mem.bytesAsSlice(u32, buf)) |*x| {
                    x.* = @bitCast(1.0 - @as(f32, @bitCast(x.*)));
                },
                64 => for (std.mem.bytesAsSlice(u64, buf)) |*x| {
                    x.* = @bitCast(1.0 - @as(f64, @bitCast(x.*)));
                },
                else => return unsupported(msg, "unknown photometric interpretation", .{}),
            },
            else => return unsupported(msg, "unknown photometric interpretation", .{}),
        },
        else => return unsupported(msg, "unknown photometric interpretation", .{}),
    }
}

// --- encoding --------------------------------------------------------------------

/// The `tiff` crate's `TiffEncoder` + `ImageEncoder::write_data`, for image-rs'
/// color types (L8, L16, RGB(A) 8 / 16 / 32F).
pub fn encode(img: Image, msg: *Message) util.EncodeError![]u8 {
    switch (img.color) {
        .La8, .La16 => {
            util.unsupportedColor(msg, "Tiff", util.colorDebug(img.color));
            return error.EncodeFailed;
        },
        else => {},
    }
    if (img.width == 0 or img.height == 0)
        return util.failEnc(msg, "Format error encoding Tiff:\nformat error: invalid dimensions: {d}x{d}", .{ img.width, img.height });
    const ch: u16 = img.color.channels();
    const sb: u16 = img.color.sampleBytes();
    const row_bytes: u64 = @as(u64, img.width) * ch * sb;
    const rows_per_strip: u64 = (1_000_000 + row_bytes - 1) / row_bytes;
    const strip_count: u64 = (@as(u64, img.height) + rows_per_strip - 1) / rows_per_strip;

    var w = try util.Writer.initCapacity(img.data.len + 256);
    errdefer w.deinit();
    // Header ("II": the crate writes native order; every target is little-endian).
    try w.write("II");
    try w.le(u16, 42);
    try w.le(u32, 0);

    var dir: std.ArrayList(Entry) = .empty;
    defer dir.deinit(util.alloc);
    const T = struct {
        fn add(list: *std.ArrayList(Entry), out: *util.Writer, tag: u16, ty: u16, count: u32, bytes: []const u8) !void {
            var e: Entry = .{ .tag = tag, .type = ty, .count = count, .offset = @splat(0) };
            if (bytes.len > 4) {
                std.mem.writeInt(u32, e.offset[0..4], @intCast(out.len()), .little);
                try out.write(bytes);
            } else {
                @memcpy(e.offset[0..bytes.len], bytes);
            }
            for (list.items) |*old| {
                if (old.tag == tag) {
                    old.* = e;
                    return;
                }
            }
            try list.append(util.alloc, e);
        }
        fn u32s(list: *std.ArrayList(Entry), out: *util.Writer, tag: u16, vals: []const u32) !void {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(util.alloc);
            for (vals) |v| try buf.appendSlice(util.alloc, &std.mem.toBytes(std.mem.nativeToLittle(u32, v)));
            try add(list, out, tag, 4, @intCast(vals.len), buf.items);
        }
        fn u16s(list: *std.ArrayList(Entry), out: *util.Writer, tag: u16, vals: []const u16) !void {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(util.alloc);
            for (vals) |v| try buf.appendSlice(util.alloc, &std.mem.toBytes(std.mem.nativeToLittle(u16, v)));
            try add(list, out, tag, 3, @intCast(vals.len), buf.items);
        }
    };
    // (`DirectoryEncoder::new` pads to a word boundary: the header is 8 bytes.)
    try T.u32s(&dir, &w, 256, &.{img.width});
    try T.u32s(&dir, &w, 257, &.{img.height});
    try T.u16s(&dir, &w, 259, &.{1});
    try T.u16s(&dir, &w, 317, &.{1});
    try T.u16s(&dir, &w, 262, &.{if (ch <= 2) 1 else 2});
    try T.u32s(&dir, &w, 278, &.{@intCast(rows_per_strip)});
    try T.u16s(&dir, &w, 277, &.{ch});
    const one_over_one = std.mem.toBytes(std.mem.nativeToLittle(u32, 1)) ++ std.mem.toBytes(std.mem.nativeToLittle(u32, 1));
    try T.add(&dir, &w, 282, 5, 1, &one_over_one);
    try T.add(&dir, &w, 283, 5, 1, &one_over_one);
    try T.u16s(&dir, &w, 296, &.{1});

    const offsets = try util.alloc.alloc(u32, @intCast(strip_count));
    defer util.alloc.free(offsets);
    const counts = try util.alloc.alloc(u32, @intCast(strip_count));
    defer util.alloc.free(counts);
    const stride = img.stride();
    for (0..@intCast(strip_count)) |s| {
        const start = s * rows_per_strip;
        const end = @min(img.height, start + rows_per_strip);
        const bytes = img.data[@intCast(start * stride)..@intCast(end * stride)];
        if (w.len() > std.math.maxInt(u32)) return util.failEnc(msg, "Format error encoding Tiff:\nplatform or format size limits exceeded", .{});
        offsets[s] = @intCast(w.len());
        counts[s] = @intCast(bytes.len);
        // (Samples are written native-endian, matching "II".)
        try w.write(bytes);
    }
    var bps: [4]u16 = @splat(sb * 8);
    try T.u16s(&dir, &w, 258, bps[0..ch]);
    var formats: [4]u16 = @splat(if (img.color == .Rgb32F or img.color == .Rgba32F) 3 else 1);
    try T.u16s(&dir, &w, 339, formats[0..ch]);
    try T.u32s(&dir, &w, 273, offsets);
    try T.u32s(&dir, &w, 279, counts);

    std.mem.sort(Entry, dir.items, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return a.tag < b.tag;
        }
    }.lt);
    if (w.len() > std.math.maxInt(u32)) return util.failEnc(msg, "Format error encoding Tiff:\nplatform or format size limits exceeded", .{});
    const ifd: u32 = @intCast(w.len());
    try w.le(u16, @intCast(dir.items.len));
    for (dir.items) |e| {
        try w.le(u16, e.tag);
        try w.le(u16, e.type);
        try w.le(u32, @intCast(e.count));
        try w.write(e.offset[0..4]);
    }
    try w.le(u32, 0);
    std.mem.writeInt(u32, w.list.items[4..8], ifd, .little);
    return w.finish();
}

test {
    _ = fax;
}

test "tiff: encode / decode round trips" {
    var msg: Message = .{};
    inline for (.{ ColorType.L8, .L16, .Rgb8, .Rgba8, .Rgb16, .Rgba16, .Rgb32F, .Rgba32F }) |color| {
        var img = try Image.init(7, 5, color);
        defer img.deinit();
        for (img.data, 0..) |*b, i| b.* = @truncate(i *% 37);
        if (color == .Rgb32F or color == .Rgba32F) for (img.samples(f32), 0..) |*f, i| {
            f.* = @as(f32, @floatFromInt(i)) / 100.0;
        };
        const out = try encode(img, &msg);
        defer util.alloc.free(out);
        var back = try decode(out, &msg);
        defer back.deinit();
        try std.testing.expectEqual(color, back.color);
        try std.testing.expectEqualSlices(u8, img.data, back.data);
    }
}

test "tiff: LZW and PackBits" {
    var msg: Message = .{};
    var out: [6]u8 = undefined;
    // PackBits: literal 3 bytes, then 3 x 0xaa.
    try packBits(&.{ 2, 1, 2, 3, 0xfe, 0xaa }, &out, &msg);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 0xaa, 0xaa, 0xaa }, &out);
    // LZW: clear, 'a', 'b', 258 ("ab"), eoi, in 9-bit codes.
    const codes = [_]u16{ 256, 'a', 'b', 258, 257 };
    var bits: [8]u8 = @splat(0);
    var pos: usize = 0;
    for (codes) |c| {
        for (0..9) |k| {
            if ((c >> @intCast(8 - k)) & 1 != 0) bits[(pos + k) / 8] |= @as(u8, 0x80) >> @intCast((pos + k) % 8);
        }
        pos += 9;
    }
    var o4: [4]u8 = undefined;
    try lzwDecode(&bits, &o4, &msg);
    try std.testing.expectEqualStrings("abab", &o4);
}
