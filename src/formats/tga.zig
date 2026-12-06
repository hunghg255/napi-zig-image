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
    const bpp = img.color.bytesPerPixel();
    const n_px = img.data.len / bpp;
    // Every packet holds at least one pixel and adds one byte to it.
    const out = try util.alloc.alloc(u8, 18 + n_px * (bpp + 1));
    errdefer util.alloc.free(out);
    var header: [18]u8 = @splat(0);
    header[2] = image_type;
    std.mem.writeInt(u16, header[12..14], @intCast(img.width), .little);
    std.mem.writeInt(u16, header[14..16], @intCast(img.height), .little);
    header[16] = alpha_bits + other_bits;
    header[17] = (alpha_bits & 0x0f) | 0x20;
    out[0..18].* = header;

    const swap = img.color == .Rgb8 or img.color == .Rgba8;
    var e: Emitter = .{ .out = out, .at = 18, .data = img.data, .bpp = bpp, .swap = swap };
    // `run_length_encode`, verbatim, with the pixels compared as integers
    // and the raw packets copied from the image (its buffer always holds
    // the last `counter` pixels).
    var counter: usize = 0;
    var prev: u32 = 0;
    var has_prev = false;
    var rle = true;
    var i: usize = 0;
    while (i < img.data.len) : (i += bpp) {
        const px = key(img.data, i, bpp);
        if (has_prev) {
            if (px == prev) {
                if (!rle and counter > 0) {
                    e.raw(i - counter * bpp, counter);
                    counter = 0;
                }
                rle = true;
            } else if (rle and counter > 0) {
                e.run(i - bpp, counter);
                counter = 0;
                rle = false;
            }
        }
        counter += 1;
        if (counter == max_run) {
            // (In a run, the previous pixel is this one.)
            if (rle) e.run(i, counter) else e.raw(i + bpp - counter * bpp, counter);
            counter = 0;
            rle = true;
        }
        prev = px;
        has_prev = true;
    }
    if (counter > 0) {
        if (rle) e.run(img.data.len - bpp, counter) else e.raw(img.data.len - counter * bpp, counter);
    }
    return util.alloc.realloc(out, e.at) catch out[0..e.at];
}

/// A pixel's bytes as one integer, for comparisons.
inline fn key(data: []const u8, i: usize, bpp: usize) u32 {
    var k: u32 = 0;
    for (0..bpp) |c| k |= @as(u32, data[i + c]) << @intCast(8 * c);
    return k;
}

const Emitter = struct {
    out: []u8,
    at: usize,
    data: []const u8,
    bpp: usize,
    swap: bool,

    /// One pixel (BGR(A) order).
    inline fn pixel(self: *Emitter, i: usize) void {
        const p = self.data[i..][0..self.bpp];
        const o = self.out[self.at..][0..self.bpp];
        @memcpy(o, p);
        if (self.swap) {
            o[0] = p[2];
            o[2] = p[0];
        }
        self.at += self.bpp;
    }

    /// A run of `count` copies of the pixel at `i`.
    fn run(self: *Emitter, i: usize, count: usize) void {
        self.out[self.at] = @intCast(0x80 | (count - 1));
        self.at += 1;
        self.pixel(i);
    }

    /// `count` pixels as they are, from `i`.
    fn raw(self: *Emitter, i: usize, count: usize) void {
        self.out[self.at] = @intCast(count - 1);
        self.at += 1;
        for (0..count) |k| self.pixel(i + k * self.bpp);
    }
};

test "tga: run-length packets" {
    var img = try Image.init(5, 1, .L8);
    defer img.deinit();
    @memcpy(img.data, &[_]u8{ 1, 1, 1, 2, 3 });
    var msg: Message = .{};
    const out = try encode(img, &msg);
    defer util.alloc.free(out);
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 1, 0x01, 2, 3 }, out[18..]);
}
