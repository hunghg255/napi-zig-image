//! The image-rs formats upstream decodes and encodes through
//! `image::load_from_memory_with_format` / `DynamicImage::write_to`, ported
//! to Zig: TIFF, BMP, ICO, PNM, TGA (encode only), DDS and Radiance HDR
//! (decode only). Encoders produce image-rs' bytes; errors carry image-rs'
//! messages (without the "Decode image failed" / "Encode to [..] error"
//! prefixes the pipeline adds).

const std = @import("std");
const image = @import("image.zig");
const codecs = @import("codecs.zig");
const Image = image.Image;
const ColorType = image.ColorType;
const Message = codecs.Message;

pub const util = @import("formats/util.zig");
pub const bmp = @import("formats/bmp.zig");
pub const ico = @import("formats/ico.zig");
pub const pnm = @import("formats/pnm.zig");
pub const tga = @import("formats/tga.zig");
pub const tiff = @import("formats/tiff.zig");
pub const dds = @import("formats/dds.zig");
pub const hdr = @import("formats/hdr.zig");

pub const DecodeError = util.DecodeError;
pub const EncodeError = util.EncodeError;

/// The encoders behind `bmp()`, `ico()`, `tiff()`, `pnm()`, `tga()` and
/// `farbfeld()`.
pub const Encoder = enum {
    bmp,
    ico,
    tiff,
    pnm,
    tga,
    farbfeld,

    /// image-rs `ImageFormat` Debug name, as in "Encode to [Bmp] error".
    pub fn debugName(self: Encoder) []const u8 {
        return switch (self) {
            .bmp => "Bmp",
            .ico => "Ico",
            .tiff => "Tiff",
            .pnm => "Pnm",
            .tga => "Tga",
            .farbfeld => "Farbfeld",
        };
    }
};

pub fn decode(format: codecs.Format, data: []const u8, msg: *Message) DecodeError!Image {
    return switch (format) {
        .bmp => bmp.decode(data, msg),
        .ico => ico.decode(data, msg),
        .pnm => pnm.decode(data, msg),
        .tiff => tiff.decode(data, msg),
        .dds => dds.decode(data, msg),
        .hdr => hdr.decode(data, msg),
        else => unreachable,
    };
}

/// `DynamicImage::write_to`: the encoder's `make_compatible_img` conversion
/// (8-bit for BMP and TGA), then the encoder. The result is malloc'd.
pub fn encode(encoder: Encoder, img: Image, msg: *Message) EncodeError![]u8 {
    switch (encoder) {
        .bmp, .tga => {
            const target: ColorType = switch (img.color) {
                .L8, .La8, .Rgb8, .Rgba8 => img.color,
                .L16 => .L8,
                .La16 => .La8,
                .Rgb16, .Rgb32F => .Rgb8,
                .Rgba16, .Rgba32F => .Rgba8,
            };
            var conv: ?Image = null;
            defer if (conv) |*c| c.deinit();
            if (target != img.color) conv = image.convert(img, target) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return util.failEnc(msg, "Memory limit exceeded", .{}),
            };
            const src = conv orelse img;
            return if (encoder == .bmp) bmp.encode(src, msg) else tga.encode(src, msg);
        },
        .ico => return ico.encode(img, msg),
        .tiff => return tiff.encode(img, msg),
        .pnm => return pnm.encode(img, msg),
        .farbfeld => {
            // Not among upstream's image-rs features.
            msg.set("The image format `Farbfeld` is not supported", .{});
            return error.EncodeFailed;
        },
    }
}

test {
    _ = util;
    _ = bmp;
    _ = ico;
    _ = pnm;
    _ = tga;
    _ = tiff;
    _ = dds;
    _ = hdr;
}
