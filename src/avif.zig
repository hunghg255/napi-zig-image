//! AVIF through libavif + libaom (the glue is `src/c/avif.c`), with
//! upstream's `AvifConfig` defaults and pixel conversions (`avif.rs`).

const std = @import("std");
const image = @import("image.zig");
const Image = image.Image;

extern fn nzi_avif_encode(pixels: [*]const u8, width: u32, height: u32, channels: c_int, quality: c_int, alpha_quality: c_int, speed: c_int, threads: c_int, yuv_format: c_int, out: *?[*]u8, out_len: *usize) c_int;
extern fn nzi_avif_decode(data: [*]const u8, len: usize, out: *?[*]u8, width: *u32, height: *u32) c_int;

/// Upstream's `ChromaSubsampling` (same order as libavif's
/// `avifPixelFormat` minus NONE: YUV444 = 1 ...).
pub const Subsampling = enum(u32) { Yuv444 = 0, Yuv422 = 1, Yuv420 = 2, Yuv400 = 3 };

/// Upstream `AvifConfig` after `From<AvifConfig> for Config`.
pub const Config = struct {
    quality: u32 = 80,
    alpha_quality: u32 = 90,
    speed: u32 = 5,
    /// null: the number of CPUs (`num_cpus::get()`).
    threads: ?u32 = null,
    subsampling: Subsampling = .Yuv444,
};

/// A libavif error: upstream reports `libavif error: <code>`.
pub const Error = error{ Avif, OutOfMemory };

/// Encodes 8-bit RGB or RGBA pixels; the result is malloc'd. `code` gets
/// libavif's result code on failure.
pub fn encode(img: Image, config: Config, code: *c_int) Error![]u8 {
    std.debug.assert(img.color == .Rgb8 or img.color == .Rgba8);
    const threads: u32 = config.threads orelse @intCast(std.Thread.getCpuCount() catch 1);
    var out: ?[*]u8 = null;
    var len: usize = 0;
    // Upstream narrows each option with `as u8` before libavif-rs clamps it.
    const q: u8 = @truncate(config.quality);
    const aq: u8 = @truncate(config.alpha_quality);
    const speed: u8 = @truncate(config.speed);
    code.* = nzi_avif_encode(img.data.ptr, img.width, img.height, img.color.channels(), q, aq, speed, @intCast(@min(threads, std.math.maxInt(c_int))), @as(c_int, @intCast(@intFromEnum(config.subsampling))) + 1, &out, &len);
    if (code.* != 0) return error.Avif;
    return out.?[0..len];
}

/// Decodes to 8-bit RGBA, as upstream (`libavif::decode_rgb`).
pub fn decode(data: []const u8, code: *c_int) Error!Image {
    var out: ?[*]u8 = null;
    var w: u32 = 0;
    var h: u32 = 0;
    code.* = nzi_avif_decode(data.ptr, data.len, &out, &w, &h);
    if (code.* != 0) return error.Avif;
    return Image.fromMalloc(w, h, .Rgba8, out.?, @as(usize, w) * h * 4);
}

test "AVIF round trip" {
    var img = try Image.init(16, 16, .Rgba8);
    defer img.deinit();
    for (img.data, 0..) |*b, i| b.* = if (i % 4 == 3) 128 else @truncate(i);
    var code: c_int = 0;
    const out = try encode(img, .{ .speed = 10, .threads = 1 }, &code);
    defer std.c.free(out.ptr);
    try std.testing.expect(std.mem.eql(u8, out[4..12], "ftypavif"));
    var back = try decode(out, &code);
    defer back.deinit();
    try std.testing.expectEqual(@as(u32, 16), back.width);
    // Alpha survives (upstream issue #42).
    try std.testing.expect(back.data[3] > 100 and back.data[3] < 160);
}
