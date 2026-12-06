const std = @import("std");
const image = @import("image.zig");
const ops = @import("ops.zig");
const resize = @import("resize.zig");

test {
    _ = image;
    _ = @import("codecs.zig");
    _ = @import("png.zig");
    _ = @import("oxipng.zig");
    _ = @import("optimize.zig");
    _ = @import("lab.zig");
    _ = @import("libm.zig");
    _ = @import("quantize.zig");
    _ = @import("exif.zig");
    _ = ops;
    _ = @import("simd.zig");
    _ = @import("adler32.zig");
    _ = @import("fdeflate.zig");
    _ = resize;
    _ = @import("pipeline.zig");
    _ = @import("avif.zig");
    _ = @import("formats.zig");
    _ = @import("svg.zig");
    _ = @import("jxl.zig");
    _ = @import("jxl_hdr.zig");
    _ = @import("heic.zig");
}

// Runs every pixel operation on every color type: instantiates all the
// comptime specialisations and checks they do not trip safety checks.
test "every op on every color type" {
    const gpa = std.testing.allocator;
    inline for (@typeInfo(image.ColorType).@"enum".field_values) |f| {
        const ct: image.ColorType = @enumFromInt(f);
        var img = try image.Image.init(9, 7, ct);
        defer img.deinit();
        switch (ct.sampleBytes()) {
            4 => for (img.samples(f32), 0..) |*s, i| {
                s.* = @as(f32, @floatFromInt(i % 17)) / 16.0;
            },
            else => for (img.data, 0..) |*b, i| {
                b.* = @truncate(i * 31);
            },
        }
        inline for (@typeInfo(ops.Transform).@"enum".field_values) |t| {
            var r = try ops.transform(img, @enumFromInt(t));
            r.deinit();
        }
        var g = try ops.grayscale(img);
        g.deinit();
        var c = try img.clone();
        defer c.deinit();
        ops.invert(&c);
        ops.contrast(&c, 25);
        ops.brighten(&c, -12);
        ops.huerotate(&c, 90);
        var o = try ops.opacity(img, 0.5);
        o.deinit();
        var b = try ops.blur(gpa, img, 1.5);
        b.deinit();
        var u = try ops.unsharpen(gpa, img, 1.0, 2);
        u.deinit();
        var k = try ops.filter3x3(img, .{ 0, -1, 0, -1, 5, -1, 0, -1, 0 });
        k.deinit();
        var rz = try resize.resize(gpa, img, 5, 3, .Lanczos3, .Cover);
        rz.deinit();
        var fr = try resize.fastResize(gpa, img, .{ .width = 4 });
        fr.deinit();
        var top = try image.convert(img, .Rgba8);
        defer top.deinit();
        try ops.overlay(&c, top, -2, 3);
        var work = try image.convert(img, ops.workingColor(ct));
        defer work.deinit();
        var t2 = try image.convert(img, work.color);
        defer t2.deinit();
        inline for (@typeInfo(ops.BlendMode).@"enum".field_values) |m| {
            ops.compositeInto(&work, t2, 1, -1, @enumFromInt(m), 0.7, m % 2 == 0);
        }
        try ops.finalizeComposite(&work, ct);
        try std.testing.expectEqual(ct, work.color);
    }
}
