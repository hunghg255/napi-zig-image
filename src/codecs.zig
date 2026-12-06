//! Bindings to the vendored C codecs (through the glue in `src/c/`) and
//! format sniffing. Declared by hand rather than with `@cImport`: napi-zig
//! compiles the root module on its own to generate the `.d.ts`, without the
//! C include paths.

const std = @import("std");
const image = @import("image.zig");
const Image = image.Image;

// --- malloc-backed allocator --------------------------------------------------

/// An allocator over the C library's `malloc`/`free`, so buffers made by
/// the C codecs and by Zig can be freed the same way (by JS's finalizer
/// through `napi.OwnedBuffer`, or by `Image.deinit`).
pub const malloc_allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &malloc_vtable };

/// The memory a `malloc_allocator` block of `len` bytes takes, near
/// enough. WebAssembly's heap (napi-zig's `malloc` over `napi.wasm_heap`)
/// puts a 16-byte header in front of every block and serves it from a
/// power-of-two slot: 10 MB of pixels take 16 MiB there. Elsewhere, `len`.
pub fn heapCost(len: usize) usize {
    if (len == 0 or !@import("builtin").cpu.arch.isWasm()) return len;
    return std.math.ceilPowerOfTwo(usize, len +| 16) catch std.math.maxInt(usize);
}

const malloc_vtable: std.mem.Allocator.VTable = .{
    .alloc = mallocAlloc,
    .resize = std.mem.Allocator.noResize,
    .remap = mallocRemap,
    .free = mallocFree,
};

/// The alignment plain `malloc` guarantees. Not `@alignOf(max_align_t)`:
/// Zig takes that from `long double`, which is a `double` on Apple Silicon
/// and on 64-bit MSVC/ARM64 Windows, giving 8, while the allocators there
/// return 16-byte aligned blocks (as glibc and musl do on 64-bit targets).
/// 8 made every `i128`/`u128` allocation (the quantizer's accumulators)
/// fail as "Out of memory" on macOS arm64.
const malloc_align: usize = blk: {
    const builtin = @import("builtin");
    const c_align = @alignOf(std.c.max_align_t);
    if (@sizeOf(usize) >= 8 and (builtin.os.tag.isDarwin() or builtin.os.tag == .windows)) break :blk @max(c_align, 16);
    break :blk c_align;
};

/// Larger alignments go through `posix_memalign`, whose blocks `free`
/// releases too. Windows has no such call (`_aligned_malloc` needs
/// `_aligned_free`), so they fail there.
const has_memalign = @import("builtin").os.tag != .windows;
// (The standard library does not declare it for WASI.)
const posix_memalign = if (@import("builtin").os.tag == .wasi) struct {
    extern "c" fn posix_memalign(memptr: *?*anyopaque, alignment: usize, size: usize) c_int;
}.posix_memalign else std.c.posix_memalign;

fn mallocAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const a = alignment.toByteUnits();
    if (a <= malloc_align) return @ptrCast(std.c.malloc(@max(len, 1)) orelse return null);
    if (!has_memalign) return null;
    var ptr: ?*anyopaque = null;
    if (posix_memalign(&ptr, @max(a, @sizeOf(usize)), @max(len, 1)) != 0) return null;
    return @ptrCast(ptr orelse return null);
}

fn mallocRemap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
    // `realloc` keeps only malloc's own alignment; the caller copies.
    if (alignment.toByteUnits() > malloc_align) return null;
    return @ptrCast(std.c.realloc(memory.ptr, @max(new_len, 1)) orelse return null);
}

fn mallocFree(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    std.c.free(memory.ptr);
}

// --- format sniffing (image-rs `guess_format` magic bytes) --------------------

pub const Format = enum {
    png,
    jpeg,
    gif,
    webp,
    pnm,
    tiff,
    tga,
    dds,
    bmp,
    ico,
    hdr,
    openexr,
    farbfeld,
    avif,
    qoi,
    heic,
    jxl,
    svg,

    /// The name `metadata().format` reports (image-rs `ImageFormat` Debug
    /// name in lower case).
    pub fn name(self: Format) []const u8 {
        return @tagName(self);
    }
};

/// Same signatures, in the same order, as image-rs 0.25 `guess_format`,
/// plus HEIC and JPEG XL, which upstream sniffs before it.
pub fn guessFormat(buf: []const u8) ?Format {
    if (@import("heic.zig").isHeic(buf)) return .heic;
    if (isJxl(buf)) return .jxl;
    const magic = [_]struct { []const u8, Format }{
        .{ "\x89PNG\r\n\x1a\n", .png },
        .{ &.{ 0xff, 0xd8, 0xff }, .jpeg },
        .{ "GIF89a", .gif },
        .{ "GIF87a", .gif },
        .{ "MM\x00*", .tiff },
        .{ "II*\x00", .tiff },
        .{ "DDS ", .dds },
        .{ "BM", .bmp },
        .{ &.{ 0, 0, 1, 0 }, .ico },
        .{ "#?RADIANCE", .hdr },
        .{ "\x76\x2f\x31\x01", .openexr },
        .{ "farbfeld", .farbfeld },
        .{ "qoif", .qoi },
    };
    if (buf.len >= 12 and std.mem.eql(u8, buf[0..4], "RIFF") and std.mem.eql(u8, buf[8..12], "WEBP")) return .webp;
    for (magic) |m| {
        if (std.mem.startsWith(u8, buf, m[0])) return m[1];
        // (AVIF sits between ICO and OpenEXR in image-rs' table.)
        if (m[1] == .ico and buf.len >= 12 and buf[0] == 0 and buf[1] == 0 and std.mem.eql(u8, buf[4..12], "ftypavif")) return .avif;
    }
    // PNM: P1..P7.
    if (buf.len >= 2 and buf[0] == 'P' and buf[1] >= '1' and buf[1] <= '7') return .pnm;
    return null;
}

fn isJxl(buf: []const u8) bool {
    if (std.mem.startsWith(u8, buf, &.{ 0xff, 0x0a })) return true;
    return std.mem.startsWith(u8, buf, &.{ 0, 0, 0, 0x0c, 'J', 'X', 'L', ' ', 0x0d, 0x0a, 0x87, 0x0a });
}

// --- JPEG (mozjpeg) -----------------------------------------------------------

const JpegInfo = extern struct { width: c_uint, height: c_uint, components: c_int, gray: c_int };
const JpegImage = extern struct { pixels: ?[*]u8, width: c_uint, height: c_uint, channels: c_int };

extern fn nzi_jpeg_info(data: [*]const u8, len: usize, info: *JpegInfo, msg: [*]u8, msg_len: usize) c_int;
extern fn nzi_jpeg_decode(data: [*]const u8, len: usize, out: *JpegImage, msg: [*]u8, msg_len: usize) c_int;
extern fn nzi_jpeg_decode_raw(data: [*]const u8, len: usize, out: *JpegImage, msg: [*]u8, msg_len: usize) c_int;
extern fn nzi_jpeg_transcode(data: [*]const u8, len: usize, optimize_scans: c_int, out: *?[*]u8, out_len: *usize, msg: [*]u8, msg_len: usize) c_int;
extern fn nzi_jpeg_encode_max(pixels: [*]const u8, width: c_uint, height: c_uint, channels: c_int, quality: c_int, out: *?[*]u8, out_len: *usize, msg: [*]u8, msg_len: usize) c_int;
extern fn nzi_jpeg_encode(pixels: [*]const u8, width: c_uint, height: c_uint, channels: c_int, quality: c_int, progressive: c_int, out: *?[*]u8, out_len: *usize, msg: [*]u8, msg_len: usize) c_int;

/// A codec's error message, kept for the JS error.
pub const Message = struct {
    buf: [200]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Message) []const u8 {
        return self.buf[0..self.len];
    }

    fn fromC(self: *Message) void {
        self.len = std.mem.indexOfScalar(u8, &self.buf, 0) orelse 0;
    }

    pub fn set(self: *Message, comptime fmt: []const u8, args: anytype) void {
        const written: []const u8 = std.fmt.bufPrint(&self.buf, fmt, args) catch &self.buf;
        self.len = written.len;
    }
};

pub const Header = struct { width: u32, height: u32, color: image.ColorType };

pub fn jpegHeader(data: []const u8, msg: *Message) error{DecodeFailed}!Header {
    var info: JpegInfo = undefined;
    msg.buf[0] = 0;
    if (nzi_jpeg_info(data.ptr, data.len, &info, &msg.buf, msg.buf.len) != 0) {
        msg.fromC();
        return error.DecodeFailed;
    }
    return .{ .width = info.width, .height = info.height, .color = if (info.gray != 0) .L8 else .Rgb8 };
}

pub fn jpegDecode(data: []const u8, msg: *Message) error{ DecodeFailed, OutOfMemory }!Image {
    var out: JpegImage = undefined;
    msg.buf[0] = 0;
    const rc = nzi_jpeg_decode(data.ptr, data.len, &out, &msg.buf, msg.buf.len);
    if (rc == -3) return error.OutOfMemory;
    if (rc != 0) {
        msg.fromC();
        if (msg.len == 0) msg.set("Invalid JPEG dimensions", .{});
        return error.DecodeFailed;
    }
    const color: image.ColorType = if (out.channels == 1) .L8 else .Rgb8;
    const len = @as(usize, out.width) * out.height * @as(usize, @intCast(out.channels));
    return Image.fromMalloc(out.width, out.height, color, out.pixels.?, len);
}

/// 8-bit samples straight from a JPEG, in its own color space (no color
/// conversion: YCbCr stays YCbCr), one channel per component. The pixels are
/// malloc'd; free them with `std.c.free`.
pub const RawJpeg = struct { pixels: []u8, width: u32, height: u32, channels: u32 };

pub fn jpegDecodeRaw(data: []const u8, msg: *Message) error{ DecodeFailed, OutOfMemory }!RawJpeg {
    var out: JpegImage = undefined;
    msg.buf[0] = 0;
    const rc = nzi_jpeg_decode_raw(data.ptr, data.len, &out, &msg.buf, msg.buf.len);
    if (rc == -3) return error.OutOfMemory;
    if (rc != 0) {
        msg.fromC();
        if (msg.len == 0) msg.set("Invalid JPEG dimensions", .{});
        return error.DecodeFailed;
    }
    const channels: u32 = @intCast(out.channels);
    const len = @as(usize, out.width) * out.height * channels;
    return .{ .pixels = out.pixels.?[0..len], .width = out.width, .height = out.height, .channels = channels };
}

/// Encodes 8-bit gray or RGB pixels. The result is malloc'd.
pub fn jpegEncode(img: Image, quality: u8, msg: *Message) error{ EncodeFailed, OutOfMemory }![]u8 {
    std.debug.assert(img.color == .L8 or img.color == .Rgb8);
    var out: ?[*]u8 = null;
    var len: usize = 0;
    msg.buf[0] = 0;
    // An empty image cannot be written by libjpeg (nor by image-rs).
    if (img.width == 0 or img.height == 0 or img.width > 65500 or img.height > 65500) {
        msg.set("Image dimensions ({d}x{d}) are too large or zero for JPEG", .{ img.width, img.height });
        return error.EncodeFailed;
    }
    if (nzi_jpeg_encode(img.data.ptr, img.width, img.height, img.color.channels(), quality, 0, &out, &len, &msg.buf, msg.buf.len) != 0) {
        msg.fromC();
        return error.EncodeFailed;
    }
    return out.?[0..len];
}

/// Lossless jpegtran-style rewrite of a JPEG with mozjpeg's defaults
/// (metadata dropped). The result is malloc'd.
pub fn jpegTranscode(data: []const u8, optimize_scans: bool, msg: *Message) error{EncodeFailed}![]u8 {
    var out: ?[*]u8 = null;
    var len: usize = 0;
    msg.buf[0] = 0;
    if (nzi_jpeg_transcode(data.ptr, data.len, @intFromBool(optimize_scans), &out, &len, &msg.buf, msg.buf.len) != 0) {
        msg.fromC();
        return error.EncodeFailed;
    }
    return out.?[0..len];
}

/// Encodes 8-bit gray or RGB pixels with mozjpeg's slow, smallest
/// profile. The result is malloc'd.
pub fn jpegEncodeMax(img: Image, quality: u8, msg: *Message) error{EncodeFailed}![]u8 {
    std.debug.assert(img.color == .L8 or img.color == .Rgb8);
    var out: ?[*]u8 = null;
    var len: usize = 0;
    msg.buf[0] = 0;
    if (img.width == 0 or img.height == 0 or img.width > 65500 or img.height > 65500) {
        msg.set("Image dimensions ({d}x{d}) are too large or zero for JPEG", .{ img.width, img.height });
        return error.EncodeFailed;
    }
    if (nzi_jpeg_encode_max(img.data.ptr, img.width, img.height, img.color.channels(), quality, &out, &len, &msg.buf, msg.buf.len) != 0) {
        msg.fromC();
        return error.EncodeFailed;
    }
    return out.?[0..len];
}

// --- WebP (libwebp) -----------------------------------------------------------

const WebpInfo = extern struct { width: c_int, height: c_int, has_alpha: c_int, has_animation: c_int, format: c_int };

extern fn nzi_webp_info(data: [*]const u8, len: usize, info: *WebpInfo) c_int;
extern fn nzi_webp_decode(data: [*]const u8, len: usize, rgba: c_int, width: *c_int, height: *c_int) ?[*]u8;
extern fn nzi_webp_encode(pixels: [*]const u8, width: c_int, height: c_int, channels: c_int, quality: f32, lossless: c_int, out: *?[*]u8) usize;

pub fn webpHeader(data: []const u8) error{DecodeFailed}!Header {
    var info: WebpInfo = undefined;
    if (nzi_webp_info(data.ptr, data.len, &info) != 0) return error.DecodeFailed;
    return .{ .width = @intCast(info.width), .height = @intCast(info.height), .color = if (info.has_alpha != 0) .Rgba8 else .Rgb8 };
}

pub fn webpDecode(data: []const u8) error{DecodeFailed}!Image {
    const header = try webpHeader(data);
    var w: c_int = 0;
    var h: c_int = 0;
    const rgba = header.color == .Rgba8;
    const ptr = nzi_webp_decode(data.ptr, data.len, @intFromBool(rgba), &w, &h) orelse return error.DecodeFailed;
    const width: u32 = @intCast(w);
    const height: u32 = @intCast(h);
    return Image.fromMalloc(width, height, header.color, ptr, @as(usize, width) * height * header.color.channels());
}

/// Encodes 8-bit RGB or RGBA pixels; null when libwebp fails. Malloc'd.
pub fn webpEncode(img: Image, quality: f32, lossless: bool) ?[]u8 {
    std.debug.assert(img.color == .Rgb8 or img.color == .Rgba8);
    var out: ?[*]u8 = null;
    const len = nzi_webp_encode(img.data.ptr, @intCast(img.width), @intCast(img.height), img.color.channels(), quality, @intFromBool(lossless), &out);
    if (len == 0 or out == null) {
        if (out) |p| std.c.free(p);
        return null;
    }
    return out.?[0..len];
}

// --- libdeflate ---------------------------------------------------------------

pub const deflate = struct {
    pub const Compressor = opaque {};
    pub const Decompressor = opaque {};
    pub const Result = enum(c_int) { success = 0, bad_data = 1, short_output = 2, insufficient_space = 3, _ };

    pub extern fn libdeflate_alloc_compressor(level: c_int) ?*Compressor;
    pub extern fn libdeflate_zlib_compress(c: *Compressor, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize) usize;
    pub extern fn libdeflate_zlib_compress_bound(c: *Compressor, in_len: usize) usize;
    pub extern fn libdeflate_free_compressor(c: *Compressor) void;
    /// A local addition (see `deps/README.md`).
    pub extern fn libdeflate_nzi_set_sparse_insertion(c: *Compressor, keep: c_uint) void;
    pub extern fn libdeflate_alloc_decompressor() ?*Decompressor;
    pub extern fn libdeflate_zlib_decompress(d: *Decompressor, in: [*]const u8, in_len: usize, out: [*]u8, out_len: usize, actual_out: ?*usize) Result;
    pub extern fn libdeflate_free_decompressor(d: *Decompressor) void;
    pub extern fn libdeflate_crc32(crc: u32, buf: [*]const u8, len: usize) u32;
    pub extern fn libdeflate_adler32(adler: u32, buf: [*]const u8, len: usize) u32;
};

test "malloc_allocator: 128-bit integers and over-aligned blocks" {
    const gpa = malloc_allocator;
    // The quantizer's accumulators: 16-byte alignment on every target.
    comptime std.debug.assert(malloc_align >= @alignOf(i128));
    const wide = try gpa.alloc(i128, 37);
    defer gpa.free(wide);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(wide.ptr), @alignOf(i128)));
    @memset(wide, -1);
    var list: std.ArrayList(u128) = .empty;
    defer list.deinit(gpa);
    for (0..1000) |i| try list.append(gpa, i);
    try std.testing.expectEqual(@as(u128, 999), list.items[999]);
    if (!has_memalign) return;
    inline for (.{ 32, 64, 4096, 16384 }) |a| {
        const buf = try gpa.alignedAlloc(u8, .fromByteUnits(a), 100);
        defer gpa.free(buf);
        try std.testing.expect(std.mem.isAligned(@intFromPtr(buf.ptr), a));
        @memset(buf, 7);
    }
}

test "guessFormat" {
    try std.testing.expectEqual(Format.png, guessFormat("\x89PNG\r\n\x1a\n....").?);
    try std.testing.expectEqual(Format.jpeg, guessFormat(&.{ 0xff, 0xd8, 0xff, 0xe0 }).?);
    try std.testing.expectEqual(Format.webp, guessFormat("RIFF\x00\x00\x00\x00WEBPVP8 ").?);
    try std.testing.expectEqual(@as(?Format, null), guessFormat("hello"));
}
