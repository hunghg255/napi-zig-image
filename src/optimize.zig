//! The standalone optimizers: `compressJpeg` and `pngQuantize` (the
//! lossless PNG optimizer lives in oxipng.zig).

const std = @import("std");
const codecs = @import("codecs.zig");
const pipeline = @import("pipeline.zig");
const Failure = pipeline.Failure;

pub const JpegOptions = struct {
    /// 100 (the default) rewrites the file losslessly.
    quality: u32 = 100,
    optimize_scans: bool = true,
};

/// upstream `compress_jpeg_sync`. The result is malloc'd.
pub fn compressJpeg(input: []const u8, opts: JpegOptions, failure: *Failure) error{Failed}![]u8 {
    var msg: codecs.Message = .{};
    if (opts.quality == 100) {
        return codecs.jpegTranscode(input, opts.optimize_scans, &msg) catch {
            // (upstream reports libjpeg errors through a Rust panic payload.)
            failure.* = Failure.init(.GenericFailure, "Compress JPEG failed Any {{ .. }}", .{});
            return error.Failed;
        };
    }
    // Upstream decodes with image-rs and re-encodes with its JPEG encoder at
    // `quality as u8`, clamped to 1..=100; mozjpeg's max-compression
    // profile is used here instead.
    const q: u8 = std.math.clamp(@as(u8, @truncate(opts.quality)), 1, 100);
    if (input.len < 2 or input[0] != 0xff or input[1] != 0xd8) {
        const start: u16 = if (input.len >= 2) std.mem.readInt(u16, input[0..2], .big) else if (input.len == 1) input[0] else 0;
        failure.* = Failure.init(.InvalidArg, "Load input jpeg image failed Format error decoding Jpeg: Error parsing image. Illegal start bytes:{X}", .{start});
        return error.Failed;
    }
    var img = codecs.jpegDecode(input, &msg) catch |err| {
        failure.* = switch (err) {
            error.OutOfMemory => Failure.outOfMemory(),
            error.DecodeFailed => Failure.init(.InvalidArg, "Load input jpeg image failed Format error decoding Jpeg: {s}", .{msg.slice()}),
        };
        return error.Failed;
    };
    defer img.deinit();
    return codecs.jpegEncodeMax(img, q, &msg) catch {
        failure.* = Failure.init(.GenericFailure, "Encode image from input jpeg failed {s}", .{msg.slice()});
        return error.Failed;
    };
}
