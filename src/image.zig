//! An in-memory image: dimensions, a color type and the pixel bytes, laid
//! out like `image`'s `DynamicImage` (interleaved channels, native-endian
//! samples), so `rawPixels()` returns the same bytes upstream does.

const std = @import("std");

/// Pixel buffers are malloc'd: codecs written in C hand theirs over without
/// a copy, and a buffer can be given to JS (`napi.OwnedBuffer`) and freed by
/// its finalizer with `free()`.
pub const allocator = @import("codecs.zig").malloc_allocator;

/// Same order and values as upstream's `JsColorType`.
pub const ColorType = enum(u8) {
    L8 = 0,
    La8 = 1,
    Rgb8 = 2,
    Rgba8 = 3,
    L16 = 4,
    La16 = 5,
    Rgb16 = 6,
    Rgba16 = 7,
    Rgb32F = 8,
    Rgba32F = 9,

    pub fn channels(self: ColorType) u8 {
        return switch (self) {
            .L8, .L16 => 1,
            .La8, .La16 => 2,
            .Rgb8, .Rgb16, .Rgb32F => 3,
            .Rgba8, .Rgba16, .Rgba32F => 4,
        };
    }

    pub fn sampleBytes(self: ColorType) u8 {
        return switch (self) {
            .L8, .La8, .Rgb8, .Rgba8 => 1,
            .L16, .La16, .Rgb16, .Rgba16 => 2,
            .Rgb32F, .Rgba32F => 4,
        };
    }

    pub fn bytesPerPixel(self: ColorType) usize {
        return @as(usize, self.channels()) * self.sampleBytes();
    }

    pub fn hasAlpha(self: ColorType) bool {
        return switch (self) {
            .La8, .Rgba8, .La16, .Rgba16, .Rgba32F => true,
            else => false,
        };
    }

    pub fn isGray(self: ColorType) bool {
        return switch (self) {
            .L8, .La8, .L16, .La16 => true,
            else => false,
        };
    }

    pub fn Sample(comptime self: ColorType) type {
        return switch (self.sampleBytes()) {
            1 => u8,
            2 => u16,
            else => f32,
        };
    }

    /// The color type with the same depth and `n` channels.
    pub fn withChannels(self: ColorType, n: u8) ColorType {
        return switch (self.sampleBytes()) {
            1 => switch (n) {
                1 => .L8,
                2 => .La8,
                3 => .Rgb8,
                else => .Rgba8,
            },
            2 => switch (n) {
                1 => .L16,
                2 => .La16,
                3 => .Rgb16,
                else => .Rgba16,
            },
            else => if (n == 4 or n == 2) .Rgba32F else .Rgb32F,
        };
    }

    /// The alpha-capable color type of the same depth and color model.
    pub fn withAlpha(self: ColorType) ColorType {
        return switch (self) {
            .L8 => .La8,
            .Rgb8 => .Rgba8,
            .L16 => .La16,
            .Rgb16 => .Rgba16,
            .Rgb32F => .Rgba32F,
            else => self,
        };
    }
};

pub const Error = error{ OutOfMemory, ImageTooLarge };

/// Images larger than this (in bytes of pixels) are refused rather than
/// allocated: 4 GiB of pixels is far beyond any real input, and the size
/// computations below stay well inside `usize` on 32-bit targets too.
pub const max_bytes: u64 = 1 << 32;

pub fn byteSize(width: u32, height: u32, color: ColorType) Error!usize {
    const n = @as(u64, width) * @as(u64, height) * color.bytesPerPixel();
    if (n > max_bytes or n > std.math.maxInt(usize)) return error.ImageTooLarge;
    return @intCast(n);
}

pub const Image = struct {
    width: u32,
    height: u32,
    color: ColorType,
    data: []u8,

    pub fn init(width: u32, height: u32, color: ColorType) Error!Image {
        const n = try byteSize(width, height, color);
        const data = try allocator.alloc(u8, n);
        return .{ .width = width, .height = height, .color = color, .data = data };
    }

    pub fn initZeroed(width: u32, height: u32, color: ColorType) Error!Image {
        const img = try init(width, height, color);
        @memset(img.data, 0);
        return img;
    }

    /// Takes over a malloc'd buffer (from a C codec).
    pub fn fromMalloc(width: u32, height: u32, color: ColorType, ptr: [*]u8, len: usize) Image {
        // (malloc's alignment suits every sample type.)
        return .{ .width = width, .height = height, .color = color, .data = ptr[0..len] };
    }

    pub fn deinit(self: *Image) void {
        if (self.data.len > 0) allocator.free(self.data);
        self.data = &.{};
        self.width = 0;
        self.height = 0;
    }

    pub fn clone(self: Image) Error!Image {
        const out = try init(self.width, self.height, self.color);
        @memcpy(out.data, self.data);
        return out;
    }

    pub fn stride(self: Image) usize {
        return @as(usize, self.width) * self.color.bytesPerPixel();
    }

    pub fn pixelCount(self: Image) usize {
        return @as(usize, self.width) * self.height;
    }

    /// The samples as `T` (`u8`, `u16` or `f32`).
    pub fn samples(self: Image, comptime T: type) []T {
        std.debug.assert(@sizeOf(T) == self.color.sampleBytes());
        const ptr: [*]T = @ptrCast(@alignCast(self.data.ptr));
        return ptr[0 .. self.data.len / @sizeOf(T)];
    }

    /// Replaces `self` with `other`, freeing the old pixels.
    pub fn replace(self: *Image, other: Image) void {
        self.deinit();
        self.* = other;
    }
};

// --- sample conversions (image-rs `FromPrimitive` semantics) -----------------

pub inline fn u16ToU8(v: u16) u8 {
    return @intCast((@as(u32, v) + 128) / 257);
}

pub inline fn u8ToU16(v: u8) u16 {
    return (@as(u16, v) << 8) | v;
}

pub inline fn f32ToU8(v: f32) u8 {
    const c = std.math.clamp(if (std.math.isNan(v)) 0 else v, 0, 1);
    return @intFromFloat(@round(c * 255.0));
}

pub inline fn f32ToU16(v: f32) u16 {
    const c = std.math.clamp(if (std.math.isNan(v)) 0 else v, 0, 1);
    return @intFromFloat(@round(c * 65535.0));
}

fn convertSample(comptime From: type, comptime To: type, v: From) To {
    if (From == To) return v;
    return switch (To) {
        u8 => switch (From) {
            u16 => u16ToU8(v),
            f32 => f32ToU8(v),
            else => unreachable,
        },
        u16 => switch (From) {
            u8 => u8ToU16(v),
            f32 => f32ToU16(v),
            else => unreachable,
        },
        f32 => switch (From) {
            u8 => std.math.clamp(@as(f32, @floatFromInt(v)) / 255.0, 0, 1),
            u16 => std.math.clamp(@as(f32, @floatFromInt(v)) / 65535.0, 0, 1),
            else => unreachable,
        },
        else => unreachable,
    };
}

fn maxOf(comptime T: type) T {
    return if (T == f32) 1.0 else std.math.maxInt(T);
}

/// image-rs `rgb_to_luma`: Rec. 709 weights, integer division.
pub inline fn luma(comptime T: type, r: T, g: T, b: T) T {
    if (T == f32) return (2126.0 * r + 7152.0 * g + 722.0 * b) / 10000.0;
    const L = if (T == u8) u32 else u64;
    const l = (2126 * @as(L, r) + 7152 * @as(L, g) + 722 * @as(L, b)) / 10000;
    return @intCast(@min(l, maxOf(T)));
}

/// Converts between any two color types, as `DynamicImage::to_*` does.
pub fn convert(src: Image, to: ColorType) Error!Image {
    if (src.color == to) return src.clone();
    var out = try Image.init(src.width, src.height, to);
    switch (src.color) {
        inline else => |from| switch (to) {
            inline else => |dst| convertPixels(from, dst, src, &out),
        },
    }
    return out;
}

fn convertPixels(comptime from: ColorType, comptime to: ColorType, src: Image, out: *Image) void {
    const S = comptime from.Sample();
    const D = comptime to.Sample();
    const sc = comptime from.channels();
    const dc = comptime to.channels();
    const in = src.samples(S);
    const o = out.samples(D);
    const n = src.pixelCount();
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const p = in[i * sc ..][0..sc];
        const q = o[i * dc ..][0..dc];
        // Alpha at the source depth, then converted.
        const alpha: D = if (comptime from.hasAlpha()) convertSample(S, D, p[sc - 1]) else maxOf(D);
        if (comptime to.isGray()) {
            const l: S = if (comptime from.isGray()) p[0] else luma(S, p[0], p[1], p[2]);
            q[0] = convertSample(S, D, l);
        } else if (comptime from.isGray()) {
            const l = convertSample(S, D, p[0]);
            q[0] = l;
            q[1] = l;
            q[2] = l;
        } else {
            q[0] = convertSample(S, D, p[0]);
            q[1] = convertSample(S, D, p[1]);
            q[2] = convertSample(S, D, p[2]);
        }
        if (comptime to.hasAlpha()) q[dc - 1] = alpha;
    }
}

test "convert rgba8 -> rgb8 / l8 / rgba16" {
    var img = try Image.init(2, 1, .Rgba8);
    defer img.deinit();
    @memcpy(img.data, &[_]u8{ 255, 0, 0, 128, 10, 20, 30, 255 });
    var rgb = try convert(img, .Rgb8);
    defer rgb.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 10, 20, 30 }, rgb.data);
    var l = try convert(img, .L8);
    defer l.deinit();
    try std.testing.expectEqual(@as(u8, 54), l.data[0]); // 2126*255/10000
    var w = try convert(img, .Rgba16);
    defer w.deinit();
    try std.testing.expectEqual(@as(u16, 0xffff), w.samples(u16)[0]);
    try std.testing.expectEqual(@as(u16, 0x8080), w.samples(u16)[3]);
}
