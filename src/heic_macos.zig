//! HEIC on macOS through ImageIO + CoreGraphics, a port of upstream's
//! `cfg(target_os = "macos")` `decode_heic` / `encode_heic`.
//!
//! The frameworks are opened with dlopen (they live in the dyld shared
//! cache), so the addon cross-compiles from Linux without the macOS SDK and
//! links nothing beyond libSystem.

const std = @import("std");
const builtin = @import("builtin");
const heic = @import("heic.zig");
const image = @import("image.zig");
const Image = image.Image;
const Failure = heic.Failure;
const Decoded = heic.Decoded;

const CFTypeRef = ?*anyopaque;
const CGFloat = f64;
const CGRect = extern struct { x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat };

// CoreGraphics / CoreFoundation constants.
const kCGImageAlphaPremultipliedLast: u32 = 1;
const kCGImageAlphaLast: u32 = 3;
const kCGImageByteOrder16Little: u32 = 1 << 12;
const kCGImageByteOrder32Big: u32 = 4 << 12;
const kCGRenderingIntentDefault: i32 = 0;
const kCFNumberSInt32Type: c_long = 3;
const kCFNumberFloat64Type: c_long = 6;
const kCFStringEncodingUTF8: u32 = 0x08000100;

/// The entry points, resolved once.
const Api = struct {
    // CoreFoundation
    CFRelease: *const fn (CFTypeRef) callconv(.c) void,
    CFDataCreate: *const fn (CFTypeRef, [*]const u8, c_long) callconv(.c) CFTypeRef,
    CFDataCreateMutable: *const fn (CFTypeRef, c_long) callconv(.c) CFTypeRef,
    CFDataGetLength: *const fn (CFTypeRef) callconv(.c) c_long,
    CFDataGetBytePtr: *const fn (CFTypeRef) callconv(.c) ?[*]const u8,
    CFDictionaryGetValue: *const fn (CFTypeRef, CFTypeRef) callconv(.c) CFTypeRef,
    CFDictionaryCreate: *const fn (CFTypeRef, [*]const CFTypeRef, [*]const CFTypeRef, c_long, *const anyopaque, *const anyopaque) callconv(.c) CFTypeRef,
    CFGetTypeID: *const fn (CFTypeRef) callconv(.c) c_ulong,
    CFNumberGetTypeID: *const fn () callconv(.c) c_ulong,
    CFNumberGetValue: *const fn (CFTypeRef, c_long, *anyopaque) callconv(.c) u8,
    CFNumberCreate: *const fn (CFTypeRef, c_long, *const anyopaque) callconv(.c) CFTypeRef,
    CFStringCreateWithCString: *const fn (CFTypeRef, [*:0]const u8, u32) callconv(.c) CFTypeRef,
    kCFTypeDictionaryKeyCallBacks: *const anyopaque,
    kCFTypeDictionaryValueCallBacks: *const anyopaque,
    // CoreGraphics
    CGColorSpaceCreateWithName: *const fn (CFTypeRef) callconv(.c) CFTypeRef,
    CGColorSpaceRelease: *const fn (CFTypeRef) callconv(.c) void,
    CGImageGetWidth: *const fn (CFTypeRef) callconv(.c) usize,
    CGImageGetHeight: *const fn (CFTypeRef) callconv(.c) usize,
    CGImageRelease: *const fn (CFTypeRef) callconv(.c) void,
    CGImageCreate: *const fn (usize, usize, usize, usize, usize, CFTypeRef, u32, CFTypeRef, ?*const CGFloat, bool, i32) callconv(.c) CFTypeRef,
    CGBitmapContextCreate: *const fn (?*anyopaque, usize, usize, usize, usize, CFTypeRef, u32) callconv(.c) CFTypeRef,
    CGContextDrawImage: *const fn (CFTypeRef, CGRect, CFTypeRef) callconv(.c) void,
    CGContextRelease: *const fn (CFTypeRef) callconv(.c) void,
    CGDataProviderCreateWithCFData: *const fn (CFTypeRef) callconv(.c) CFTypeRef,
    CGDataProviderRelease: *const fn (CFTypeRef) callconv(.c) void,
    kCGColorSpaceSRGB: *const CFTypeRef,
    // ImageIO
    CGImageSourceCreateWithData: *const fn (CFTypeRef, CFTypeRef) callconv(.c) CFTypeRef,
    CGImageSourceCopyPropertiesAtIndex: *const fn (CFTypeRef, usize, CFTypeRef) callconv(.c) CFTypeRef,
    CGImageSourceCreateImageAtIndex: *const fn (CFTypeRef, usize, CFTypeRef) callconv(.c) CFTypeRef,
    CGImageDestinationCreateWithData: *const fn (CFTypeRef, CFTypeRef, usize, CFTypeRef) callconv(.c) CFTypeRef,
    CGImageDestinationAddImage: *const fn (CFTypeRef, CFTypeRef, CFTypeRef) callconv(.c) void,
    CGImageDestinationFinalize: *const fn (CFTypeRef) callconv(.c) bool,
    kCGImagePropertyDepth: *const CFTypeRef,
    kCGImagePropertyOrientation: *const CFTypeRef,
    kCGImageDestinationLossyCompressionQuality: *const CFTypeRef,
    // libobjc (upstream runs both directions inside an autorelease pool)
    objc_autoreleasePoolPush: *const fn () callconv(.c) ?*anyopaque,
    objc_autoreleasePoolPop: *const fn (?*anyopaque) callconv(.c) void,
};

const libraries = .{
    .{ "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", .{
        "CFRelease",                     "CFDataCreate",                    "CFDataCreateMutable", "CFDataGetLength",
        "CFDataGetBytePtr",              "CFDictionaryGetValue",            "CFDictionaryCreate",  "CFGetTypeID",
        "CFNumberGetTypeID",             "CFNumberGetValue",                "CFNumberCreate",      "CFStringCreateWithCString",
        "kCFTypeDictionaryKeyCallBacks", "kCFTypeDictionaryValueCallBacks",
    } },
    .{ "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", .{
        "CGColorSpaceCreateWithName", "CGColorSpaceRelease",   "CGImageGetWidth",    "CGImageGetHeight",
        "CGImageRelease",             "CGImageCreate",         "CGBitmapContextCreate", "CGContextDrawImage",
        "CGContextRelease",           "CGDataProviderCreateWithCFData", "CGDataProviderRelease", "kCGColorSpaceSRGB",
    } },
    .{ "/System/Library/Frameworks/ImageIO.framework/ImageIO", .{
        "CGImageSourceCreateWithData",      "CGImageSourceCopyPropertiesAtIndex", "CGImageSourceCreateImageAtIndex",
        "CGImageDestinationCreateWithData", "CGImageDestinationAddImage",         "CGImageDestinationFinalize",
        "kCGImagePropertyDepth",            "kCGImagePropertyOrientation",        "kCGImageDestinationLossyCompressionQuality",
    } },
    .{ "/usr/lib/libobjc.A.dylib", .{ "objc_autoreleasePoolPush", "objc_autoreleasePoolPop" } },
};

var api_state: enum(u8) { unloaded, loaded, missing } = .unloaded;
var api: Api = undefined;
var api_mutex: std.Io.Mutex = .init;
const io = std.Io.Threaded.global_single_threaded.io();

fn load() ?*const Api {
    api_mutex.lockUncancelable(io);
    defer api_mutex.unlock(io);
    if (api_state == .unloaded) api_state = if (resolve()) .loaded else .missing;
    return if (api_state == .loaded) &api else null;
}

fn resolve() bool {
    inline for (libraries) |lib| {
        // The handles are kept for the life of the process.
        const handle = std.c.dlopen(lib[0], .{ .LAZY = true, .LOCAL = true }) orelse return false;
        inline for (lib[1]) |name| {
            const sym = std.c.dlsym(handle, name) orelse return false;
            @field(api, name) = @ptrCast(@alignCast(sym));
        }
    }
    return true;
}

fn unavailable(failure: *Failure) error{Failed} {
    return failure.set(false, "HEIC: cannot load ImageIO / CoreGraphics", .{});
}

/// A CFNumber value of an ImageIO property dictionary, as `i32`.
fn dictI32(a: *const Api, dict: CFTypeRef, key: CFTypeRef) ?i32 {
    const value = a.CFDictionaryGetValue(dict, key) orelse return null;
    if (a.CFGetTypeID(value) != a.CFNumberGetTypeID()) return null;
    var out: i32 = 0;
    // (Upstream's `as_i32` gives None for a lossy conversion; ImageIO stores
    // depth and orientation as integers.)
    if (a.CFNumberGetValue(value, kCFNumberSInt32Type, &out) == 0) return null;
    return out;
}

pub fn decode(data: []const u8, failure: *Failure) error{Failed}!Decoded {
    const a = load() orelse return unavailable(failure);
    const pool = a.objc_autoreleasePoolPush();
    defer a.objc_autoreleasePoolPop(pool);

    const cf_data = a.CFDataCreate(null, data.ptr, @intCast(data.len)) orelse
        return failure.set(false, "Out of memory", .{});
    defer a.CFRelease(cf_data);
    const source = a.CGImageSourceCreateWithData(cf_data, null) orelse
        return failure.set(true, "HEIC: not a decodable HEIC (CGImageSource::with_data returned null)", .{});
    defer a.CFRelease(source);

    var depth: i32 = 8;
    var orientation: ?u16 = null;
    if (a.CGImageSourceCopyPropertiesAtIndex(source, 0, null)) |props| {
        defer a.CFRelease(props);
        if (dictI32(a, props, a.kCGImagePropertyDepth.*)) |d| depth = d;
        if (dictI32(a, props, a.kCGImagePropertyOrientation.*)) |o| {
            if (o >= 1 and o <= 8) orientation = @intCast(o);
        }
    }
    const sixteen = depth > 8;

    const cg_image = a.CGImageSourceCreateImageAtIndex(source, 0, null) orelse
        return failure.set(true, "HEIC: failed to create image (CGImageSource::image_at_index returned null)", .{});
    defer a.CGImageRelease(cg_image);
    const width = a.CGImageGetWidth(cg_image);
    const height = a.CGImageGetHeight(cg_image);
    if (width == 0 or height == 0) return failure.set(true, "HEIC: decoded image has zero dimensions", .{});
    if (width > std.math.maxInt(u32) or height > std.math.maxInt(u32))
        return failure.set(true, "HEIC: image dimensions overflow", .{});

    const color_space = a.CGColorSpaceCreateWithName(a.kCGColorSpaceSRGB.*) orelse
        return failure.set(false, "HEIC: failed to create sRGB color space", .{});
    defer a.CGColorSpaceRelease(color_space);

    var img = Image.initZeroed(@intCast(width), @intCast(height), if (sixteen) .Rgba16 else .Rgba8) catch |err| switch (err) {
        error.OutOfMemory => return failure.set(false, "Out of memory", .{}),
        else => return failure.set(true, "HEIC: image dimensions overflow", .{}),
    };
    errdefer img.deinit();
    const rect: CGRect = .{ .x = 0, .y = 0, .w = @floatFromInt(width), .h = @floatFromInt(height) };
    if (sixteen) {
        const info = kCGImageAlphaPremultipliedLast | kCGImageByteOrder16Little;
        const ctx = a.CGBitmapContextCreate(img.data.ptr, width, height, 16, width * 8, color_space, info) orelse
            return failure.set(false, "HEIC: failed to create 16-bit bitmap context", .{});
        a.CGContextDrawImage(ctx, rect, cg_image);
        a.CGContextRelease(ctx);
        const px: []u16 = @alignCast(std.mem.bytesAsSlice(u16, img.data));
        var i: usize = 0;
        while (i < px.len) : (i += 4) {
            const alpha = px[i + 3];
            inline for (0..3) |c| px[i + c] = heic.unpremultiplyU16(px[i + c], alpha);
        }
    } else {
        const info = kCGImageAlphaPremultipliedLast | kCGImageByteOrder32Big;
        const ctx = a.CGBitmapContextCreate(img.data.ptr, width, height, 8, width * 4, color_space, info) orelse
            return failure.set(false, "HEIC: failed to create 8-bit bitmap context", .{});
        a.CGContextDrawImage(ctx, rect, cg_image);
        a.CGContextRelease(ctx);
        const px = img.data;
        var i: usize = 0;
        while (i < px.len) : (i += 4) {
            const alpha = px[i + 3];
            inline for (0..3) |c| px[i + c] = heic.unpremultiplyU8(px[i + c], alpha);
        }
    }
    return .{ .image = img, .orientation = orientation };
}

/// ImageIO has no lossless HEIC mode, and 1.0 engages a near-lossless path
/// the software encoder rejects on hosts without a media engine (upstream).
const max_compression_quality: f64 = 0.9;

pub fn encode(src: Image, config: heic.Config, failure: *Failure) error{Failed}![]u8 {
    const quality = @min(@as(f64, @floatFromInt(@min(config.quality orelse 80, 100))) / 100.0, max_compression_quality);
    const sixteen = if (config.bit_depth) |d| switch (d) {
        8 => false,
        10 => true,
        else => isSixteen(src.color),
    } else isSixteen(src.color);
    if (src.width == 0 or src.height == 0) return failure.set(true, "HEIC: image has zero dimensions", .{});
    const a = load() orelse return unavailable(failure);

    // Straight RGBA, 8 or 16 bits (native = little endian u16).
    const target: image.ColorType = if (sixteen) .Rgba16 else .Rgba8;
    var conv: ?Image = null;
    defer if (conv) |*c| c.deinit();
    if (src.color != target) conv = image.convert(src, target) catch return failure.set(false, "Out of memory", .{});
    const pixels = conv orelse src;

    const pool = a.objc_autoreleasePoolPush();
    defer a.objc_autoreleasePoolPop(pool);

    const color_space = a.CGColorSpaceCreateWithName(a.kCGColorSpaceSRGB.*) orelse
        return failure.set(false, "HEIC: failed to create sRGB color space", .{});
    defer a.CGColorSpaceRelease(color_space);

    const width: usize = src.width;
    const height: usize = src.height;
    const bpc: usize = if (sixteen) 16 else 8;
    const info: u32 = kCGImageAlphaLast | (if (sixteen) kCGImageByteOrder16Little else kCGImageByteOrder32Big);

    const data = a.CFDataCreate(null, pixels.data.ptr, @intCast(pixels.data.len)) orelse
        return failure.set(false, "Out of memory", .{});
    defer a.CFRelease(data);
    const provider = a.CGDataProviderCreateWithCFData(data) orelse
        return failure.set(false, "HEIC: failed to create CGDataProvider", .{});
    defer a.CGDataProviderRelease(provider);
    const cg_image = a.CGImageCreate(width, height, bpc, bpc * 4, width * bpc / 2, color_space, info, provider, null, false, kCGRenderingIntentDefault) orelse
        return failure.set(false, "HEIC: failed to create CGImage", .{});
    defer a.CGImageRelease(cg_image);

    const out = a.CFDataCreateMutable(null, 0) orelse
        return failure.set(false, "HEIC: failed to allocate output buffer", .{});
    defer a.CFRelease(out);
    const uti = a.CFStringCreateWithCString(null, "public.heic", kCFStringEncodingUTF8) orelse
        return failure.set(false, "Out of memory", .{});
    defer a.CFRelease(uti);
    const dest = a.CGImageDestinationCreateWithData(out, uti, 1, null) orelse
        return failure.set(false, "HEIC: encoder unavailable (CGImageDestination)", .{});
    defer a.CFRelease(dest);

    const number = a.CFNumberCreate(null, kCFNumberFloat64Type, &quality) orelse
        return failure.set(false, "Out of memory", .{});
    defer a.CFRelease(number);
    const keys = [_]CFTypeRef{a.kCGImageDestinationLossyCompressionQuality.*};
    const values = [_]CFTypeRef{number};
    const props = a.CFDictionaryCreate(null, &keys, &values, 1, a.kCFTypeDictionaryKeyCallBacks, a.kCFTypeDictionaryValueCallBacks) orelse
        return failure.set(false, "Out of memory", .{});
    defer a.CFRelease(props);

    a.CGImageDestinationAddImage(dest, cg_image, props);
    if (!a.CGImageDestinationFinalize(dest)) return failure.set(false, "HEIC: finalize failed", .{});

    const len: usize = @intCast(a.CFDataGetLength(out));
    const bytes = image.allocator.alloc(u8, len) catch return failure.set(false, "Out of memory", .{});
    if (len > 0) @memcpy(bytes, a.CFDataGetBytePtr(out).?[0..len]);
    return bytes;
}

fn isSixteen(c: image.ColorType) bool {
    return switch (c) {
        .Rgba16, .Rgb16, .L16, .La16 => true,
        else => false,
    };
}

comptime {
    // macOS is little endian everywhere (the 16-bit layout relies on it).
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}
