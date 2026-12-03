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

// --- pngQuantize -------------------------------------------------------------------

const image = @import("image.zig");
const png = @import("png.zig");
const quantize = @import("quantize.zig");
const oxipng = @import("oxipng.zig");

pub const QuantOptions = struct {
    min_quality: ?u32 = null,
    max_quality: ?u32 = null,
    speed: ?u32 = null,
    posterization: ?u32 = null,
    colors: ?u32 = null,
    use_zopfli: ?bool = null,
    merge_down: ?bool = null,
};

/// upstream `validate_png_quant_options`.
fn validateQuant(o: QuantOptions, failure: *Failure) error{Failed}!void {
    if (o.speed) |s| if (s < 1 or s > 10) {
        failure.* = Failure.init(.InvalidArg, "speed must be between 1 and 10, got {d}", .{s});
        return error.Failed;
    };
    const min = o.min_quality orelse 70;
    const max = o.max_quality orelse 99;
    if (min > 100) {
        failure.* = Failure.init(.InvalidArg, "minQuality must be between 0 and 100, got {d}", .{min});
        return error.Failed;
    }
    if (max > 100) {
        failure.* = Failure.init(.InvalidArg, "maxQuality must be between 0 and 100, got {d}", .{max});
        return error.Failed;
    }
    if (o.colors) |c| if (c < 1 or c > 256) {
        failure.* = Failure.init(.InvalidArg, "colors must be between 1 and 256, got {d}", .{c});
        return error.Failed;
    };
    if (o.colors == null and min > max) {
        failure.* = Failure.init(.InvalidArg, "minQuality ({d}) must not exceed maxQuality ({d})", .{ min, max });
        return error.Failed;
    }
    if (o.use_zopfli == true) {
        failure.* = Failure.init(.InvalidArg, "useZopfli requires the `png_quantize_zopfli` cargo feature (enables oxipng/zopfli)", .{});
        return error.Failed;
    }
}

/// upstream `QuantizeConfig::from_options`.
fn quantConfig(o: QuantOptions) quantize.Config {
    const max_quality: f64 = @floatFromInt(@min(o.max_quality orelse 99, 100));
    const ramp = @round(2.0 + (max_quality / 100.0) * (max_quality / 100.0) * 254.0);
    const max_colors: i64 = if (o.colors) |n| std.math.clamp(@as(i64, n), 1, 256) else @intFromFloat(ramp);
    const speed: i32 = @intCast(std.math.clamp(o.speed orelse 5, 1, 10));
    return .{
        .max_colors = @intCast(std.math.clamp(max_colors, 1, 256)),
        .min_quality = @intCast(@min(o.min_quality orelse 70, 100)),
        .kmeans_iters = @intCast(@max(10 - speed, 0)),
        .dither = speed <= 9,
        .posterization = @intCast(@min(o.posterization orelse 0, 7)),
        .merge_down = o.colors == null and (o.merge_down orelse false),
    };
}

/// upstream `png_quantize_inner`. The result is malloc'd.
pub fn pngQuantize(input: []const u8, o: QuantOptions, failure: *Failure) error{Failed}![]u8 {
    const gpa = codecs.malloc_allocator;
    try validateQuant(o, failure);
    var msg: codecs.Message = .{};
    if (input.len < 8 and std.mem.startsWith(u8, png.signature, input)) {
        failure.* = Failure.init(.InvalidArg, "Decode png failed unexpected end of file", .{});
        return error.Failed;
    }
    if (input.len < 8 or !std.mem.eql(u8, input[0..8], png.signature)) {
        failure.* = Failure.init(.InvalidArg, "Decode png failed Format error decoding Png: Invalid PNG signature.", .{});
        return error.Failed;
    }
    var decoded = png.decode(input, &msg) catch |err| {
        failure.* = switch (err) {
            error.OutOfMemory => Failure.outOfMemory(),
            else => Failure.init(.InvalidArg, "Decode png failed {s}", .{msg.slice()}),
        };
        return error.Failed;
    };
    defer decoded.deinit();
    var rgba = image.convert(decoded, .Rgba8) catch {
        failure.* = Failure.outOfMemory();
        return error.Failed;
    };
    defer rgba.deinit();
    const cfg = quantConfig(o);
    const px = std.mem.bytesAsSlice(quantize.Rgba, rgba.data);
    var out = quantize.quantize(gpa, @alignCast(px), rgba.width, rgba.height, cfg) catch {
        failure.* = Failure.outOfMemory();
        return error.Failed;
    };
    defer out.deinit(gpa);
    if (out.quality < cfg.min_quality) {
        failure.* = Failure.init(.GenericFailure, "Quantization quality {d} below requested minimum {d}", .{ out.quality, cfg.min_quality });
        return error.Failed;
    }
    // Upstream writes the palette image with lodepng and re-encodes it with
    // oxipng (all reductions, the five filters, libdeflate level 12); the
    // indexed image goes to the oxipng port directly here.
    const encoded = oxipng.encodeIndexed(rgba.width, rgba.height, out.palette, out.indices, .{ .compression = 12 }) catch {
        failure.* = Failure.outOfMemory();
        return error.Failed;
    };
    // Never grow the file, unless a palette size was asked for.
    if (o.colors == null and encoded.len >= input.len) {
        gpa.free(encoded);
        return gpa.dupe(u8, input) catch {
            failure.* = Failure.outOfMemory();
            return error.Failed;
        };
    }
    return encoded;
}
