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
    if (a <= malloc_align) {
        if (BigCache.enabled and len >= BigCache.min_size) if (big_cache.take(len)) |p| return p;
        return @ptrCast(std.c.malloc(@max(len, 1)) orelse return null);
    }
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

fn mallocFree(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
    if (BigCache.enabled and memory.len >= BigCache.min_size and alignment.toByteUnits() <= malloc_align) {
        if (big_cache.put(memory.ptr)) return;
    }
    std.c.free(memory.ptr);
}

// --- large-block cache -------------------------------------------------------

/// A few recently freed large blocks (pixel buffers, encoder outputs), kept
/// for the next allocations of about the same size instead of going back to
/// `free`.
///
/// A call typically allocates two or three blocks of the image's size (the
/// source pixels, the result handed to JS, a conversion), and they are
/// freed in bursts, when V8 collects the `Transformer`s and `Buffer`s. glibc
/// then finds tens of megabytes free at the top of a heap and gives them
/// back to the kernel (`brk`, `MADV_DONTNEED`), so the next calls fault
/// every page in again: about 700 page faults per 2.8 MB block, which cost
/// more than encoding a TIFF or BMP. Blocks kept here stay mapped. malloc's
/// own (process-wide) settings are left alone.
///
/// Bounded by `max_blocks` and `max_bytes` (the blocks kept longest make
/// room for new ones), shared by every thread behind a spin lock (held for
/// a few loads and stores). Linux only: glibc and musl have
/// `malloc_usable_size` for a block's real capacity. Every block is a plain
/// malloc block, so whoever ends up owning one may still `free` it.
const BigCache = struct {
    const enabled = @import("builtin").os.tag == .linux;
    /// Smaller blocks are left to malloc's free lists.
    const min_size: usize = 256 * 1024;
    const glibc = @import("builtin").abi.isGnu();
    const max_blocks = 8;
    /// All blocks together.
    const max_bytes: usize = 32 * 1024 * 1024;

    lock: std.atomic.Value(bool) = .init(false),
    ptrs: [max_blocks][*]u8 = undefined,
    caps: [max_blocks]usize = undefined,
    count: usize = 0,
    bytes: usize = 0,

    fn acquire(self: *BigCache) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn release(self: *BigCache) void {
        self.lock.store(false, .release);
    }

    /// The smallest kept block that holds `len` bytes without wasting more
    /// than a quarter of it.
    fn take(self: *BigCache, len: usize) ?[*]u8 {
        self.acquire();
        defer self.release();
        var best: ?usize = null;
        for (self.caps[0..self.count], 0..) |cap, i| {
            if (cap < len or cap - len > len / 4) continue;
            if (best == null or cap < self.caps[best.?]) best = i;
        }
        const i = best orelse return null;
        const p = self.ptrs[i];
        self.remove(i);
        return p;
    }

    /// Keeps `ptr`, making room by freeing the blocks kept longest (blocks
    /// of a size nobody asks for again do not stay). False when the block
    /// alone is over the limit.
    fn put(self: *BigCache, ptr: [*]u8) bool {
        const cap = std.c.malloc_usable_size(ptr);
        // glibc: a block it mapped on its own (usable size: whole pages
        // less a 16-byte header, which a heap block's never is, being 8
        // more than a multiple of 16) goes back to `free`, which
        // unmaps it and raises malloc's mmap threshold to its size, so
        // that later blocks that large come from the heap and can be kept.
        // Holding on to it would leave the threshold low and every block
        // missed here freshly mapped.
        if (glibc and (cap + 16) % 4096 == 0) return false;
        if (cap > max_bytes) return false;
        var evicted: [max_blocks][*]u8 = undefined;
        var n: usize = 0;
        {
            self.acquire();
            defer self.release();
            while (self.count == max_blocks or cap > max_bytes - self.bytes) : (n += 1) {
                evicted[n] = self.ptrs[0];
                self.remove(0);
            }
            self.ptrs[self.count] = ptr;
            self.caps[self.count] = cap;
            self.count += 1;
            self.bytes += cap;
        }
        for (evicted[0..n]) |p| std.c.free(p);
        return true;
    }

    /// (Keeps the others in the order they came.)
    fn remove(self: *BigCache, i: usize) void {
        self.bytes -= self.caps[i];
        self.count -= 1;
        std.mem.copyForwards([*]u8, self.ptrs[i..self.count], self.ptrs[i + 1 .. self.count + 1]);
        std.mem.copyForwards(usize, self.caps[i..self.count], self.caps[i + 1 .. self.count + 1]);
    }
};

var big_cache: BigCache = .{};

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

test "malloc_allocator: large blocks are reused, within bounds" {
    if (!BigCache.enabled) return error.SkipZigTest;
    const gpa = malloc_allocator;
    // (glibc may map the first block on its own, which is not kept: it
    // comes from the heap once that block has been freed.)
    var hit = false;
    for (0..3) |_| {
        const a = try gpa.alloc(u8, 3 << 20);
        @memset(a, 1);
        const a_ptr = a.ptr;
        gpa.free(a);
        // The same size: the kept block.
        const b = try gpa.alloc(u8, 3 << 20);
        defer gpa.free(b);
        if (b.ptr == a_ptr) hit = true;
    }
    try std.testing.expect(hit);
    // Much smaller: not that block (too much of it would be wasted).
    const big = try gpa.alloc(u8, 3 << 20);
    const big_ptr = big.ptr;
    gpa.free(big);
    const small = try gpa.alloc(u8, 1 << 20);
    try std.testing.expect(small.ptr != big_ptr);
    gpa.free(small);
    // Never more than the limits.
    var blocks: [BigCache.max_blocks + 2][]u8 = undefined;
    for (&blocks) |*blk| blk.* = try gpa.alloc(u8, 6 << 20);
    for (blocks) |blk| gpa.free(blk);
    try std.testing.expect(big_cache.bytes <= BigCache.max_bytes);
    try std.testing.expect(big_cache.count <= BigCache.max_blocks);
}

test "guessFormat" {
    try std.testing.expectEqual(Format.png, guessFormat("\x89PNG\r\n\x1a\n....").?);
    try std.testing.expectEqual(Format.jpeg, guessFormat(&.{ 0xff, 0xd8, 0xff, 0xe0 }).?);
    try std.testing.expectEqual(Format.webp, guessFormat("RIFF\x00\x00\x00\x00WEBPVP8 ").?);
    try std.testing.expectEqual(@as(?Format, null), guessFormat("hello"));
}
