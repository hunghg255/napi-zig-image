//! JPEG XL decoding: libjxl through `src/c/jxl.c`, plus the PQ / HLG tone
//! mapping of `jxl_hdr.zig`, with upstream's semantics (`jxl.rs`): the first
//! displayed frame, upright, straight alpha, sRGB, 8-bit for files with <= 8
//! bits per sample and 16-bit otherwise.

const std = @import("std");
const image = @import("image.zig");
const codecs = @import("codecs.zig");
const hdr_mod = @import("jxl_hdr.zig");
const Image = image.Image;
const gpa = codecs.malloc_allocator;

const CImage = extern struct {
    pixels: ?*anyopaque,
    width: u32,
    height: u32,
    channels: c_int,
    sample_bytes: c_int,
    hdr: c_int,
    hdr_from_u8: c_int,
    gray: c_int,
    xyb: c_int,
    intensity_target: f32,
    white_xy: [2]f64,
    primaries_xy: [6]f64,
};

comptime {
    // The decoder's thread pool (`nzi_jxl_parallel_runner`).
    _ = @import("jxl_runner.zig");
}

extern fn nzi_jxl_decode(data: [*]const u8, len: usize, out: *CImage, msg: [*]u8, msg_len: usize) c_int;

pub const Error = error{ DecodeFailed, OutOfMemory };

/// `jxl.rs` `is_jxl`: a bare codestream (`FF 0A`) or the container signature.
pub fn isJxl(buf: []const u8) bool {
    if (std.mem.startsWith(u8, buf, &.{ 0xff, 0x0a })) return true;
    return std.mem.startsWith(u8, buf, &.{ 0, 0, 0, 0x0c, 'J', 'X', 'L', ' ', 0x0d, 0x0a, 0x87, 0x0a });
}

/// `round(v * 255 / 65535)` without the division.
inline fn u16ToU8(value: u16) u8 {
    const v: u32 = value;
    const hi = (v >> 8) + (((v & 0xff) + 128) >> 8);
    return @intCast((v - hi + 128) >> 8);
}

fn colorType(channels: c_int, sixteen: bool) image.ColorType {
    return switch (channels) {
        1 => if (sixteen) .L16 else .L8,
        2 => if (sixteen) .La16 else .La8,
        3 => if (sixteen) .Rgb16 else .Rgb8,
        else => if (sixteen) .Rgba16 else .Rgba8,
    };
}

/// Decodes the first frame. On `DecodeFailed`, `msg` holds the reason
/// (upstream prefixes it with "Decode jxl image failed: ").
pub fn decode(data: []const u8, msg: *codecs.Message) Error!Image {
    var out: CImage = undefined;
    msg.buf[0] = 0;
    const rc = nzi_jxl_decode(data.ptr, data.len, &out, &msg.buf, msg.buf.len);
    if (rc == -3) return error.OutOfMemory;
    if (rc != 0) {
        msg.len = std.mem.indexOfScalar(u8, &msg.buf, 0) orelse 0;
        return error.DecodeFailed;
    }
    const channels: usize = @intCast(out.channels);
    const samples = @as(usize, out.width) * out.height * channels;
    const bytes: usize = @intCast(out.sample_bytes);
    const raw: [*]u8 = @ptrCast(out.pixels.?);
    if (out.hdr == 0) {
        return Image.fromMalloc(out.width, out.height, colorType(out.channels, bytes == 2), raw, samples * bytes);
    }

    // PQ / HLG: tone map the codes to 16-bit sRGB.
    errdefer std.c.free(raw);
    const hdr = try gpa.create(hdr_mod.HdrToSrgb);
    defer gpa.destroy(hdr);
    const params: hdr_mod.Params = .{
        .transfer = if (out.hdr == 1) .pq else .hlg,
        .gray = out.gray != 0,
        .white = out.white_xy,
        .primaries = out.primaries_xy,
        .intensity_target = out.intensity_target,
        .xyb = out.xyb != 0,
    };
    if (!try hdr.init(params)) {
        msg.set("cannot build an ICC profile for the image color space", .{});
        return error.DecodeFailed;
    }
    var pixels16: []u16 = undefined;
    if (bytes == 4) {
        const codes: [*]const f32 = @ptrCast(@alignCast(raw));
        pixels16 = try gpa.alloc(u16, samples);
        hdr.applyF32(codes[0..samples], pixels16, channels);
        std.c.free(raw);
    } else {
        pixels16 = @as([*]u16, @ptrCast(@alignCast(raw)))[0..samples];
        hdr.applyU16(pixels16, channels);
    }
    errdefer gpa.free(pixels16);
    if (out.hdr_from_u8 != 0) {
        // An 8-bit file, tone mapped at 16 bits: rounded back to 8 bits.
        const pixels8 = try gpa.alloc(u8, samples);
        for (pixels8, pixels16) |*d, s| d.* = u16ToU8(s);
        gpa.free(pixels16);
        return Image.fromMalloc(out.width, out.height, colorType(out.channels, false), pixels8.ptr, samples);
    }
    return Image.fromMalloc(out.width, out.height, colorType(out.channels, true), @ptrCast(pixels16.ptr), samples * 2);
}

test "isJxl" {
    try std.testing.expect(isJxl(&.{ 0xff, 0x0a }));
    try std.testing.expect(isJxl(&.{ 0, 0, 0, 0x0c, 'J', 'X', 'L', ' ', 0x0d, 0x0a, 0x87, 0x0a, 0, 0, 0, 0x14 }));
    try std.testing.expect(!isJxl(&.{ 0, 0, 0, 0x0c, 'J', 'X', 'L', ' ' }));
    try std.testing.expect(!isJxl(&.{ 0xff, 0xd8, 0xff, 0xe0 }));
    try std.testing.expect(!isJxl(&.{}));
    try std.testing.expect(!isJxl(&.{0xff}));
}

test "u16ToU8 matches the rounded division" {
    var v: u32 = 0;
    while (v <= 65535) : (v += 1) try std.testing.expectEqual(@as(u8, @intCast((v * 255 + 32767) / 65535)), u16ToU8(@intCast(v)));
}

test "decode errors" {
    var msg: codecs.Message = .{};
    try std.testing.expectError(error.DecodeFailed, decode(&.{ 0xff, 0x0a }, &msg));
    try std.testing.expectEqualStrings("truncated input", msg.slice());
}
