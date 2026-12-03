//! HEIC / HEIF through the operating system's HEVC codec, as upstream
//! (`heic.rs`): Apple ImageIO + CoreGraphics on macOS (`heic_macos.zig`),
//! the Windows Imaging Component on Windows (`heic_windows.zig`). No HEVC
//! codec is shipped (the OS holds the patent license); every other platform
//! rejects HEIC with upstream's messages.
//!
//! The OS libraries are loaded at run time (dlopen / COM), so cross
//! compiling needs neither the macOS SDK nor a Windows SDK.

const std = @import("std");
const builtin = @import("builtin");
const image = @import("image.zig");
const Image = image.Image;

/// Upstream's `HeicConfig`.
pub const Config = struct {
    /// Lossy quality 0-100 (default 80).
    quality: ?u32 = null,
    /// Output bit depth, 8 or 10.
    bit_depth: ?u8 = null,
};

/// An error with upstream's status code and message.
pub const Failure = struct {
    invalid_arg: bool = false,
    buf: [300]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Failure, invalid_arg: bool, comptime fmt: []const u8, args: anytype) error{Failed} {
        self.invalid_arg = invalid_arg;
        const written: []const u8 = std.fmt.bufPrint(&self.buf, fmt, args) catch &self.buf;
        self.len = written.len;
        return error.Failed;
    }

    pub fn slice(self: *const Failure) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Decoded = struct { image: Image, orientation: ?u16 };

const backend = switch (builtin.os.tag) {
    .macos => @import("heic_macos.zig"),
    .windows => @import("heic_windows.zig"),
    else => struct {
        fn decode(_: []const u8, failure: *Failure) error{Failed}!Decoded {
            return failure.set(true, "HEIC decoding is only supported on macOS and Windows", .{});
        }
        fn encode(_: Image, _: Config, failure: *Failure) error{Failed}![]u8 {
            return failure.set(false, "HEIC encoding is only available on macOS and Windows", .{});
        }
    },
};

/// Decodes the primary image (macOS: with the orientation ImageIO reports,
/// not applied; Windows: upright, 8-bit).
pub fn decode(data: []const u8, failure: *Failure) error{Failed}!Decoded {
    return backend.decode(data, failure);
}

/// Encodes to HEIC; the result is malloc'd.
pub fn encode(img: Image, config: Config, failure: *Failure) error{Failed}![]u8 {
    return backend.encode(img, config, failure);
}

/// Brands that mark an ISOBMFF/HEIF container as HEVC-coded image content.
const heif_brands = [_]*const [4]u8{ "heic", "heix", "heim", "heis", "hevc", "hevx", "hevm", "hevs", "mif1", "msf1", "heif" };
/// AVIF brands: such a file keeps the AVIF path even with a HEIF brand.
const avif_brands = [_]*const [4]u8{ "avif", "avis" };

fn isBrand(brand: []const u8, comptime list: []const *const [4]u8) bool {
    for (list) |b| if (std.mem.eql(u8, brand, b)) return true;
    return false;
}

/// Upstream `is_heic`: an `ftyp` box with a HEIF brand (major or
/// compatible) and no AVIF brand anywhere in it.
pub fn isHeic(buf: []const u8) bool {
    if (buf.len < 12 or !std.mem.eql(u8, buf[4..8], "ftyp")) return false;
    const major = buf[8..12];
    // Only a declared size of at least a minimal ftyp bounds the scan
    // (0 means "to the end of the file").
    const declared = std.mem.readInt(u32, buf[0..4], .big);
    const end = if (declared >= 16) @min(declared, buf.len) else buf.len;
    if (isBrand(major, &avif_brands)) return false;
    var found = isBrand(major, &heif_brands);
    var offset: usize = 16;
    while (offset + 4 <= end) : (offset += 4) {
        const brand = buf[offset..][0..4];
        if (isBrand(brand, &avif_brands)) return false;
        if (isBrand(brand, &heif_brands)) found = true;
    }
    return found;
}

/// Straight alpha from premultiplied (CoreGraphics renders premultiplied).
pub fn unpremultiplyU8(c: u8, a: u8) u8 {
    if (a == 0) return 0;
    return @intCast(@min((@as(u32, c) * 255 + a / 2) / a, 255));
}

pub fn unpremultiplyU16(c: u16, a: u16) u16 {
    if (a == 0) return 0;
    return @intCast(@min((@as(u32, c) * 65535 + a / 2) / a, 65535));
}

fn ftyp(buf: []u8, major: *const [4]u8, compatible: []const *const [4]u8, size: ?u32) []u8 {
    var n: usize = 16;
    @memcpy(buf[4..8], "ftyp");
    @memcpy(buf[8..12], major);
    @memset(buf[12..16], 0);
    for (compatible) |b| {
        @memcpy(buf[n..][0..4], b);
        n += 4;
    }
    std.mem.writeInt(u32, buf[0..4], size orelse @intCast(n), .big);
    return buf[0..n];
}

test "isHeic: upstream's cases" {
    var b: [64]u8 = undefined;
    for (heif_brands) |brand| try std.testing.expect(isHeic(ftyp(&b, brand, &.{}, null)));
    try std.testing.expect(isHeic(ftyp(&b, "abcd", &.{"heic"}, null)));
    try std.testing.expect(isHeic(ftyp(&b, "abcd", &.{ "wxyz", "heic" }, null)));
    try std.testing.expect(!isHeic(ftyp(&b, "avif", &.{}, null)));
    try std.testing.expect(!isHeic(ftyp(&b, "avis", &.{}, null)));
    try std.testing.expect(!isHeic(ftyp(&b, "avif", &.{"mif1"}, null)));
    try std.testing.expect(!isHeic(ftyp(&b, "mif1", &.{"avif"}, null)));
    try std.testing.expect(!isHeic(ftyp(&b, "msf1", &.{"avis"}, null)));
    try std.testing.expect(isHeic(ftyp(&b, "mif1", &.{"heic"}, null)));
    try std.testing.expect(!isHeic("\x89PNG\r\n\x1a\n\x00\x00\x00\x00"));
    try std.testing.expect(!isHeic("\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01"));
    try std.testing.expect(!isHeic("\x00\x00ftyp\x00\x00heic"));
    try std.testing.expect(!isHeic(""));
    try std.testing.expect(!isHeic("\x00\x00\x00\x18ftyp"));
    try std.testing.expect(isHeic(ftyp(&b, "abcd", &.{"heic"}, std.math.maxInt(u32))));
    try std.testing.expect(isHeic(ftyp(&b, "heic", &.{}, 0)));
    const short = ftyp(&b, "abcd", &.{}, null);
    b[short.len] = 'h';
    b[short.len + 1] = 'e';
    try std.testing.expect(!isHeic(b[0 .. short.len + 2]));
}

test "unpremultiply" {
    try std.testing.expectEqual(@as(u8, 200), unpremultiplyU8(200, 255));
    try std.testing.expectEqual(@as(u8, 0), unpremultiplyU8(0, 255));
    try std.testing.expectEqual(@as(u8, 255), unpremultiplyU8(255, 255));
    try std.testing.expectEqual(@as(u8, 100), unpremultiplyU8(50, 128));
    try std.testing.expectEqual(@as(u8, 0), unpremultiplyU8(200, 0));
    try std.testing.expectEqual(@as(u8, 255), unpremultiplyU8(200, 100));
    try std.testing.expectEqual(@as(u16, 50000), unpremultiplyU16(50000, 65535));
    try std.testing.expectEqual(@as(u16, 65535), unpremultiplyU16(65535, 65535));
    try std.testing.expectEqual(@as(u16, 20000), unpremultiplyU16(10000, 32768));
    try std.testing.expectEqual(@as(u16, 0), unpremultiplyU16(40000, 0));
    try std.testing.expectEqual(@as(u16, 65535), unpremultiplyU16(40000, 20000));
}

test "off macOS / Windows: upstream's errors" {
    if (builtin.os.tag == .macos or builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Failure = .{};
    var b: [16]u8 = undefined;
    try std.testing.expectError(error.Failed, decode(ftyp(&b, "heic", &.{}, null), &f));
    try std.testing.expect(f.invalid_arg);
    try std.testing.expectEqualStrings("HEIC decoding is only supported on macOS and Windows", f.slice());
    var img = try Image.init(1, 1, .Rgba8);
    defer img.deinit();
    try std.testing.expectError(error.Failed, encode(img, .{}, &f));
    try std.testing.expect(!f.invalid_arg);
    try std.testing.expectEqualStrings("HEIC encoding is only available on macOS and Windows", f.slice());
}
