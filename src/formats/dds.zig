//! DDS: image-rs 0.25 `codecs::dds` + `dxt`. Decodes DXT1 (to RGB8), DXT3
//! and DXT5 (to RGBA8), from the FourCC or a DX10 header (BC1..BC3).

const std = @import("std");
const util = @import("util.zig");
const image = @import("../image.zig");
const codecs = @import("../codecs.zig");
const Image = image.Image;
const Message = codecs.Message;

const Variant = enum { dxt1, dxt3, dxt5 };

fn fmtErr(msg: *Message, comptime fmt: []const u8, args: anytype) error{DecodeFailed} {
    return util.fail(msg, "Format error decoding Dds: " ++ fmt, args);
}

fn unsupported(msg: *Message, comptime fmt: []const u8, args: anytype) error{DecodeFailed} {
    return util.fail(msg, "The decoder for Dds does not support the format features " ++ fmt, args);
}

pub fn decode(data: []const u8, msg: *Message) util.DecodeError!Image {
    var r: util.Reader = .{ .data = data, .msg = msg };
    if (!std.mem.eql(u8, try r.bytes(4), "DDS ")) return fmtErr(msg, "DDS signature not found", .{});
    const size = try r.le(u32);
    if (size != 124) return fmtErr(msg, "Invalid DDS header size: {d}", .{size});
    const required: u32 = 0x1 | 0x2 | 0x4 | 0x1000;
    const valid: u32 = 0x1 | 0x2 | 0x4 | 0x8 | 0x1000 | 0x20000 | 0x80000 | 0x0080_0000;
    const flags = try r.le(u32);
    if (flags & (required | ~valid) != required) return fmtErr(msg, "Invalid DDS header flags: 0x{X:0>8}", .{flags});
    const height = try r.le(u32);
    const width = try r.le(u32);
    try r.skip(12 + 44); // pitch, depth, mipmaps, reserved
    const pf_size = try r.le(u32);
    if (pf_size != 32) return fmtErr(msg, "Invalid DDS PixelFormat size: {d}", .{pf_size});
    const pf_flags = try r.le(u32);
    const fourcc = (try r.bytes(4))[0..4].*;
    try r.skip(20 + 8 + 12); // bit count + masks, caps, caps2, reserved
    if (pf_flags & 0x4 == 0) return util.fail(msg, "The image format `DDS` is not supported", .{});
    const variant: Variant = if (std.mem.eql(u8, &fourcc, "DXT1"))
        .dxt1
    else if (std.mem.eql(u8, &fourcc, "DXT3"))
        .dxt3
    else if (std.mem.eql(u8, &fourcc, "DXT5"))
        .dxt5
    else if (std.mem.eql(u8, &fourcc, "DX10")) blk: {
        const dxgi = try r.le(u32);
        const dim = try r.le(u32);
        const misc = try r.le(u32);
        const array_size = try r.le(u32);
        const misc2 = try r.le(u32);
        if (dxgi > 132) return fmtErr(msg, "Invalid DDS DXGI format: {d}", .{dxgi});
        if (dim < 2 or dim > 4) return fmtErr(msg, "Invalid DDS resource dimension: {d}", .{dim});
        if (misc != 0 and misc != 4) return fmtErr(msg, "Invalid DDS DX10 header flags: 0x{X:0>8}", .{misc});
        if (dim == 4 and array_size != 1) return fmtErr(msg, "Invalid DDS DX10 array size: {d}", .{array_size});
        if (misc2 > 4) return fmtErr(msg, "Invalid DDS DX10 header flags: 0x{X:0>8}", .{misc2});
        break :blk switch (dxgi) {
            70...72 => .dxt1,
            73...75 => .dxt3,
            76...78 => .dxt5,
            else => return unsupported(msg, "DDS DXGI Format {d}", .{dxgi}),
        };
    } else return unsupported(msg, "DDS FourCC [{d}, {d}, {d}, {d}]", .{ fourcc[0], fourcc[1], fourcc[2], fourcc[3] });
    if (width % 4 != 0 or height % 4 != 0) return util.fail(msg, "The Image's dimensions are either too small or too large", .{});
    const color: image.ColorType = if (variant == .dxt1) .Rgb8 else .Rgba8;
    var img = try util.newImage(width, height, color, msg);
    errdefer img.deinit();
    const blocks_x = width / 4;
    const enc_block: usize = if (variant == .dxt1) 8 else 16;
    const ch: usize = if (variant == .dxt1) 3 else 4;
    const row_len = enc_block * blocks_x;
    for (0..height / 4) |by| {
        // (`read_exact_vec`: a short read is "unexpected end of file".)
        if (r.remaining().len < row_len) return util.fail(msg, "unexpected end of file", .{});
        const src = try r.bytes(row_len);
        for (0..blocks_x) |bx| {
            var block: [64]u8 = undefined;
            const s = src[bx * enc_block ..][0..enc_block];
            switch (variant) {
                .dxt1 => colors(s[0..8], block[0..48], true),
                .dxt3 => {
                    const t = std.mem.readInt(u64, s[0..8], .little);
                    for (0..16) |i| block[i * 4 + 3] = (@as(u8, @truncate(t >> @intCast(i * 4))) & 0xf) * 0x11;
                    colors(s[8..16], block[0..64], false);
                },
                .dxt5 => {
                    var t: u64 = 0;
                    var k: usize = 8;
                    while (k > 2) {
                        k -= 1;
                        t = (t << 8) | s[k];
                    }
                    const alphas = alphaTable(s[0], s[1]);
                    for (0..16) |i| block[i * 4 + 3] = alphas[@intCast((t >> @intCast(i * 3)) & 7)];
                    colors(s[8..16], block[0..64], false);
                },
            }
            for (0..4) |line| {
                const y = by * 4 + line;
                const dst = img.data[(y * width + bx * 4) * ch ..][0 .. 4 * ch];
                @memcpy(dst, block[line * 4 * ch ..][0 .. 4 * ch]);
            }
        }
    }
    return img;
}

fn enc565(v: u16) [3]u8 {
    const r = (v >> 11) & 0x1f;
    const g = (v >> 5) & 0x3f;
    const b = v & 0x1f;
    return .{ @intCast(r * 0xff / 0x1f), @intCast(g * 0xff / 0x3f), @intCast(b * 0xff / 0x1f) };
}

fn alphaTable(a0: u8, a1: u8) [8]u8 {
    var t = [8]u8{ a0, a1, 0, 0, 0, 0, 0, 0xff };
    if (a0 > a1) {
        for (2..8) |i| t[i] = @intCast(((8 - i) * @as(usize, a0) + (i - 1) * @as(usize, a1)) / 7);
    } else {
        for (2..6) |i| t[i] = @intCast(((6 - i) * @as(usize, a0) + (i - 1) * @as(usize, a1)) / 5);
    }
    return t;
}

fn colors(src: *const [8]u8, dest: []u8, dxt1: bool) void {
    const pitch = dest.len / 16;
    const c0 = std.mem.readInt(u16, src[0..2], .little);
    const c1 = std.mem.readInt(u16, src[2..4], .little);
    const table = std.mem.readInt(u32, src[4..8], .little);
    var cs = [4][3]u8{ enc565(c0), enc565(c1), .{ 0, 0, 0 }, .{ 0, 0, 0 } };
    if (c0 > c1 or !dxt1) {
        for (0..3) |i| {
            cs[2][i] = @intCast((@as(u16, cs[0][i]) * 2 + cs[1][i] + 1) / 3);
            cs[3][i] = @intCast((@as(u16, cs[0][i]) + @as(u16, cs[1][i]) * 2 + 1) / 3);
        }
    } else {
        for (0..3) |i| cs[2][i] = @intCast((@as(u16, cs[0][i]) + cs[1][i] + 1) / 2);
    }
    for (0..16) |i| @memcpy(dest[i * pitch ..][0..3], &cs[(table >> @intCast(i * 2)) & 3]);
}

test "dds: DXT1 block" {
    var buf: [128 + 8]u8 = @splat(0);
    @memcpy(buf[0..4], "DDS ");
    std.mem.writeInt(u32, buf[4..8], 124, .little);
    std.mem.writeInt(u32, buf[8..12], 0x1007, .little);
    std.mem.writeInt(u32, buf[12..16], 4, .little);
    std.mem.writeInt(u32, buf[16..20], 4, .little);
    std.mem.writeInt(u32, buf[76..80], 32, .little);
    std.mem.writeInt(u32, buf[80..84], 4, .little);
    @memcpy(buf[84..88], "DXT1");
    // color0 = white, color1 = black, all texels index 1.
    std.mem.writeInt(u16, buf[128..130], 0xffff, .little);
    std.mem.writeInt(u32, buf[132..136], 0x55555555, .little);
    var msg: Message = .{};
    var img = try decode(&buf, &msg);
    defer img.deinit();
    try std.testing.expectEqual(image.ColorType.Rgb8, img.color);
    try std.testing.expectEqual(@as(u8, 0), img.data[0]);
}
