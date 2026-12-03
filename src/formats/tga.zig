//! TGA encoding: image-rs 0.25 `TgaEncoder` (run-length encoded, top-left
//! origin, BGR(A) order). Upstream never decodes TGA: image-rs cannot sniff
//! it, so a TGA input fails format detection.

const std = @import("std");
const util = @import("util.zig");
const image = @import("../image.zig");
const codecs = @import("../codecs.zig");
const Image = image.Image;
const Message = codecs.Message;

const max_run = 128;

/// `img` is 8-bit (L8, La8, Rgb8 or Rgba8): `formats.encode` converts.
pub fn encode(img: Image, msg: *Message) util.EncodeError![]u8 {
    if (img.width == 0 or img.height == 0) return util.failEnc(msg, "Format error encoding Tga:\nInvalid TGA size: {d}x{d}", .{ img.width, img.height });
    if (img.width > 0xffff) return util.failEnc(msg, "Format error encoding Tga:\nInvalid TGA width: {d}", .{img.width});
    if (img.height > 0xffff) return util.failEnc(msg, "Format error encoding Tga:\nInvalid TGA height: {d}", .{img.height});
    const alpha_bits: u8, const other_bits: u8, const image_type: u8 = switch (img.color) {
        .Rgba8 => .{ 8, 24, 10 },
        .Rgb8 => .{ 0, 24, 10 },
        .La8 => .{ 8, 8, 11 },
        .L8 => .{ 0, 8, 11 },
        else => unreachable,
    };
    var w = try util.Writer.initCapacity(18 + img.data.len / 2);
    errdefer w.deinit();
    var header: [18]u8 = @splat(0);
    header[2] = image_type;
    std.mem.writeInt(u16, header[12..14], @intCast(img.width), .little);
    std.mem.writeInt(u16, header[14..16], @intCast(img.height), .little);
    header[16] = alpha_bits + other_bits;
    header[17] = (alpha_bits & 0x0f) | 0x20;
    try w.write(&header);

    const bpp = img.color.bytesPerPixel();
    const swap = img.color == .Rgb8 or img.color == .Rgba8;
    // `run_length_encode`, verbatim.
    var buf: [max_run * 4]u8 = undefined;
    var buf_len: usize = 0;
    var counter: usize = 0;
    var prev: ?[4]u8 = null;
    var rle = true;
    var i: usize = 0;
    while (i < img.data.len) : (i += bpp) {
        var px: [4]u8 = undefined;
        @memcpy(px[0..bpp], img.data[i..][0..bpp]);
        if (swap) std.mem.swap(u8, &px[0], &px[2]);
        if (prev) |p| {
            if (std.mem.eql(u8, px[0..bpp], p[0..bpp])) {
                if (!rle and counter > 0) {
                    try w.byte(@intCast(counter - 1));
                    try w.write(buf[0..buf_len]);
                    counter = 0;
                    buf_len = 0;
                }
                rle = true;
            } else if (rle and counter > 0) {
                try w.byte(@intCast(0x80 | (counter - 1)));
                try w.write(p[0..bpp]);
                counter = 0;
                rle = false;
                buf_len = 0;
            }
        }
        counter += 1;
        @memcpy(buf[buf_len..][0..bpp], px[0..bpp]);
        buf_len += bpp;
        if (counter == max_run) {
            if (rle) {
                try w.byte(@intCast(0x80 | (counter - 1)));
                try w.write(prev.?[0..bpp]);
            } else {
                try w.byte(@intCast(counter - 1));
                try w.write(buf[0..buf_len]);
            }
            counter = 0;
            rle = true;
            buf_len = 0;
        }
        prev = px;
    }
    if (counter > 0) {
        if (rle) {
            try w.byte(@intCast(0x80 | (counter - 1)));
            try w.write(prev.?[0..bpp]);
        } else {
            try w.byte(@intCast(counter - 1));
            try w.write(buf[0..buf_len]);
        }
    }
    return w.finish();
}

test "tga: run-length packets" {
    var img = try Image.init(5, 1, .L8);
    defer img.deinit();
    @memcpy(img.data, &[_]u8{ 1, 1, 1, 2, 3 });
    var msg: Message = .{};
    const out = try encode(img, &msg);
    defer util.alloc.free(out);
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 1, 0x01, 2, 3 }, out[18..]);
}
