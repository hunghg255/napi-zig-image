//! ICO: image-rs 0.25 `codecs::ico`. Decodes the best entry (most bits per
//! pixel, then largest), PNG or BMP (with its AND mask); encodes one PNG
//! entry, as `IcoEncoder` does.

const std = @import("std");
const util = @import("util.zig");
const bmp = @import("bmp.zig");
const png = @import("../png.zig");
const image = @import("../image.zig");
const codecs = @import("../codecs.zig");
const Image = image.Image;
const Message = codecs.Message;

const Entry = struct {
    width: u8,
    height: u8,
    bits_per_pixel: u16,
    image_length: u32,
    image_offset: u32,

    fn realWidth(self: Entry) u32 {
        return if (self.width == 0) 256 else self.width;
    }

    fn realHeight(self: Entry) u32 {
        return if (self.height == 0) 256 else self.height;
    }

    fn matches(self: Entry, w: u32, h: u32) bool {
        return self.realWidth() == @min(w, 256) and self.realHeight() == @min(h, 256);
    }
};

/// (bits per pixel, area), compared lexicographically.
fn score(e: Entry) u64 {
    return (@as(u64, e.bits_per_pixel) << 32) | (e.realWidth() * e.realHeight());
}

fn fmtErr(msg: *Message, comptime fmt: []const u8, args: anytype) error{DecodeFailed} {
    return util.fail(msg, "Format error decoding Ico: " ++ fmt, args);
}

pub fn decode(data: []const u8, msg: *Message) util.DecodeError!Image {
    var r: util.Reader = .{ .data = data, .msg = msg };
    _ = try r.le(u16);
    _ = try r.le(u16);
    const count = try r.le(u16);
    // image-rs pops the last entry as the first candidate, then replaces it
    // with any strictly better one, in file order.
    var first_max: ?Entry = null;
    var last: Entry = undefined;
    for (0..count) |i| {
        var e: Entry = undefined;
        e.width = try r.byte();
        e.height = try r.byte();
        _ = try r.byte();
        _ = try r.byte();
        if (try r.le(u16) > 256) return fmtErr(msg, "ICO image entry has too many color planes or too large hotspot value", .{});
        e.bits_per_pixel = try r.le(u16);
        if (e.bits_per_pixel > 256) return fmtErr(msg, "ICO image entry has too many bits per pixel or too large hotspot value", .{});
        e.image_length = try r.le(u32);
        e.image_offset = try r.le(u32);
        if (i + 1 == count) {
            last = e;
        } else if (first_max == null or score(e) > score(first_max.?)) {
            first_max = e;
        }
    }
    if (count == 0) return fmtErr(msg, "ICO directory contains no image", .{});
    const entry = if (first_max) |m| (if (score(m) > score(last)) m else last) else last;
    r.seek(entry.image_offset);
    const sig = try r.bytes(8);
    const rest = data[entry.image_offset..];
    if (std.mem.eql(u8, sig, png.signature)) {
        var img = png.decode(rest, msg) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ImageTooLarge => return util.fail(msg, "Memory limit exceeded", .{}),
            error.DecodeFailed => return error.DecodeFailed,
        };
        errdefer img.deinit();
        if (entry.image_length < 8) return fmtErr(msg, "Entry specified a length that is shorter than PNG header!", .{});
        if (!entry.matches(img.width, img.height))
            return fmtErr(msg, "Entry({d}, {d}) and PNG({d}, {d}) dimensions do not match!", .{ entry.realWidth(), entry.realHeight(), img.width, img.height });
        if (img.color != .Rgba8) return fmtErr(msg, "The PNG is not in RGBA format!", .{});
        return img;
    }
    var d = try bmp.Decoder.init(rest, msg, true);
    const width: u32 = @intCast(d.width);
    const height: u32 = @intCast(d.height);
    if (!entry.matches(width, height))
        return fmtErr(msg, "Entry({d}, {d}) and BMP({d}, {d}) dimensions do not match!", .{ entry.realWidth(), entry.realHeight(), width, height });
    var img = try util.newImageZeroed(width, height, .Rgba8, msg);
    errdefer img.deinit();
    try d.readImageData(img.data);
    // The AND mask after the pixels, when the entry has room for it.
    const image_end: u64 = @as(u64, entry.image_offset) + d.r.pos;
    const data_end: u64 = @as(u64, entry.image_offset) + entry.image_length;
    const mask_row_bytes: u64 = (@as(u64, width) + 31) / 32 * 4;
    const mask_length = mask_row_bytes * height;
    if (data_end >= image_end + mask_length) {
        for (0..height) |y| {
            var x: u32 = 0;
            for (0..@as(usize, @intCast(mask_row_bytes))) |_| {
                const mask = try d.r.byte();
                var bit: u4 = 8;
                while (bit > 0) {
                    bit -= 1;
                    if (x >= width) break;
                    if (mask & (@as(u8, 1) << @intCast(bit)) != 0) img.data[((height - y - 1) * width + x) * 4 + 3] = 0;
                    x += 1;
                }
            }
        }
    } else if (data_end != image_end) {
        return fmtErr(msg, "ICO image data size did not match expected size", .{});
    }
    return img;
}

/// One PNG entry (`IcoFrame::as_png` with `PngEncoder::new`'s defaults:
/// fast compression, adaptive filtering).
pub fn encode(img: Image, msg: *Message) util.EncodeError![]u8 {
    const encoded = png.encode(img, .fast, .adaptive, msg) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EncodeFailed => return error.EncodeFailed,
    };
    defer util.alloc.free(encoded);
    if (img.width < 1 or img.width > 256)
        return util.failEnc(msg, "The parameter is malformed: the image width must be `1..=256`, instead width {d} was provided", .{img.width});
    if (img.height < 1 or img.height > 256)
        return util.failEnc(msg, "The parameter is malformed: the image height must be `1..=256`, instead height {d} was provided", .{img.height});
    var out = try util.Writer.initCapacity(22 + encoded.len);
    errdefer out.deinit();
    try out.le(u16, 0);
    try out.le(u16, 1);
    try out.le(u16, 1);
    try out.byte(@truncate(img.width));
    try out.byte(@truncate(img.height));
    try out.byte(0);
    try out.byte(0);
    try out.le(u16, 0);
    try out.le(u16, @intCast(img.color.bytesPerPixel() * 8));
    try out.le(u32, @intCast(encoded.len));
    try out.le(u32, 22);
    try out.write(encoded);
    return out.finish();
}

test "ico: PNG entry round trip" {
    var img = try Image.init(4, 3, .Rgba8);
    defer img.deinit();
    for (img.data, 0..) |*b, i| b.* = @truncate(i * 5);
    var msg: Message = .{};
    const out = try encode(img, &msg);
    defer util.alloc.free(out);
    var back = try decode(out, &msg);
    defer back.deinit();
    try std.testing.expectEqualSlices(u8, img.data, back.data);
}
