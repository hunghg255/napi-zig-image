//! BMP: image-rs 0.25 `codecs::bmp`. Decodes core / info / V2..V5 headers,
//! 1/2/4/8-bit palettes, RLE4 / RLE8, 16/24/32-bit RGB and bitfields, to RGB8
//! or RGBA8 (RGBA when the bitfields have an alpha mask, and always for the
//! BMPs inside ICO files). Encodes RGB8 (24-bit), RGBA8 (32-bit V4 header)
//! and gray (8-bit with a gray palette), as `BmpEncoder`.

const std = @import("std");
const util = @import("util.zig");
const image = @import("../image.zig");
const codecs = @import("../codecs.zig");
const Image = image.Image;
const Message = codecs.Message;

const lut3 = [8]u8{ 0, 36, 73, 109, 146, 182, 219, 255 };
const lut4 = [16]u8{ 0, 17, 34, 51, 68, 85, 102, 119, 136, 153, 170, 187, 204, 221, 238, 255 };
const lut5 = [32]u8{ 0, 8, 16, 25, 33, 41, 49, 58, 66, 74, 82, 90, 99, 107, 115, 123, 132, 140, 148, 156, 165, 173, 181, 189, 197, 206, 214, 222, 230, 239, 247, 255 };
const lut6 = [64]u8{ 0, 4, 8, 12, 16, 20, 24, 28, 32, 36, 40, 45, 49, 53, 57, 61, 65, 69, 73, 77, 81, 85, 89, 93, 97, 101, 105, 109, 113, 117, 121, 125, 130, 134, 138, 142, 146, 150, 154, 158, 162, 166, 170, 174, 178, 182, 186, 190, 194, 198, 202, 206, 210, 215, 219, 223, 227, 231, 235, 239, 243, 247, 251, 255 };

const Bitfield = struct {
    shift: u5 = 0,
    len: u32 = 0,

    fn fromMask(mask: u32, max_len: u32, msg: *Message) error{DecodeFailed}!Bitfield {
        if (mask == 0) return .{};
        var shift: u32 = @ctz(mask);
        var len: u32 = @ctz(~(mask >> @intCast(shift)));
        if (len != @popCount(mask)) return fmtErr(msg, "Non-contiguous bitfield mask", .{});
        if (len + shift > max_len) return fmtErr(msg, "Invalid bitfield mask", .{});
        if (len > 8) {
            shift += len - 8;
            len = 8;
        }
        return .{ .shift = @intCast(shift), .len = len };
    }

    fn read(self: Bitfield, data: u32) u8 {
        const d = data >> self.shift;
        return switch (self.len) {
            1 => @truncate((d & 1) * 0xff),
            2 => @truncate((d & 3) * 0x55),
            3 => lut3[d & 7],
            4 => lut4[d & 0xf],
            5 => lut5[d & 0x1f],
            6 => lut6[d & 0x3f],
            7 => @truncate(((d & 0x7f) << 1) | ((d & 0x7f) >> 6)),
            8 => @truncate(d),
            else => unreachable,
        };
    }
};

const Bitfields = struct {
    r: Bitfield,
    g: Bitfield,
    b: Bitfield,
    a: Bitfield,

    fn eql(self: Bitfields, o: Bitfields) bool {
        return std.meta.eql(self, o);
    }
};

const rgb555: Bitfields = .{ .r = .{ .len = 5, .shift = 10 }, .g = .{ .len = 5, .shift = 5 }, .b = .{ .len = 5, .shift = 0 }, .a = .{} };
const rgb888: Bitfields = .{ .r = .{ .len = 8, .shift = 24 }, .g = .{ .len = 8, .shift = 16 }, .b = .{ .len = 8, .shift = 8 }, .a = .{} };
const rgba8888: Bitfields = .{ .r = .{ .len = 8, .shift = 16 }, .g = .{ .len = 8, .shift = 8 }, .b = .{ .len = 8, .shift = 0 }, .a = .{ .len = 8, .shift = 24 } };

fn fmtErr(msg: *Message, comptime fmt: []const u8, args: anytype) error{DecodeFailed} {
    return util.fail(msg, "Format error decoding Bmp: " ++ fmt, args);
}

fn unsupported(msg: *Message, comptime fmt: []const u8, args: anytype) error{DecodeFailed} {
    return util.fail(msg, "The decoder for Bmp does not support the format features " ++ fmt, args);
}

const ImageType = enum { palette, rgb16, rgb24, rgb32, rgba32, rle8, rle4, bitfields16, bitfields32 };
const HeaderType = enum { core, info, v2, v3, v4, v5 };

/// `BmpDecoder` after `read_metadata`.
pub const Decoder = struct {
    r: util.Reader,
    header_type: HeaderType = .info,
    width: i32 = 0,
    height: i32 = 0,
    data_offset: usize = 0,
    top_down: bool = false,
    no_file_header: bool = false,
    add_alpha: bool = false,
    image_type: ImageType = .palette,
    bit_count: u16 = 0,
    colors_used: u32 = 0,
    palette: [256][3]u8 = undefined,
    bitfields: ?Bitfields = null,

    fn channels(self: *const Decoder) usize {
        return if (self.add_alpha) 4 else 3;
    }

    fn checkOverflow(self: *Decoder) error{DecodeFailed}!void {
        if (self.width <= 0 or self.height <= 0)
            return unsupported(self.r.msg, "Image dimensions ({d}x{d} w/{d} channels) are too large", .{ self.width, self.height, self.channels() });
    }

    pub fn init(data: []const u8, msg: *Message, ico: bool) error{DecodeFailed}!Decoder {
        var d: Decoder = .{ .r = .{ .data = data, .msg = msg } };
        if (ico) {
            d.no_file_header = true;
            d.add_alpha = true;
        }
        try d.readMetadata();
        if (ico) d.height = @divTrunc(d.height, 2);
        return d;
    }

    fn readMetadata(self: *Decoder) error{DecodeFailed}!void {
        const r = &self.r;
        if (!self.no_file_header) {
            const sig = try r.bytes(2);
            if (!std.mem.eql(u8, sig, "BM")) return fmtErr(r.msg, "BMP signature not found", .{});
            _ = try r.le(u32);
            _ = try r.le(u32);
            self.data_offset = try r.le(u32);
        }
        const header_offset = r.pos;
        const header_size = try r.le(u32);
        const header_end = header_offset + header_size;
        self.header_type = switch (header_size) {
            12 => .core,
            40 => .info,
            52 => .v2,
            56 => .v3,
            108 => .v4,
            124 => .v5,
            else => if (header_size < 12)
                return fmtErr(r.msg, "Bitmap header too small ({d} bytes)", .{header_size})
            else
                return unsupported(r.msg, "Unknown bitmap header type (size={d})", .{header_size}),
        };
        if (self.header_type == .core) {
            self.width = try r.le(u16);
            self.height = try r.le(u16);
            try self.checkOverflow();
            if (try r.le(u16) != 1) return fmtErr(r.msg, "More than one plane", .{});
            self.bit_count = try r.le(u16);
            self.image_type = switch (self.bit_count) {
                1, 4, 8 => .palette,
                24 => .rgb24,
                else => return fmtErr(r.msg, "Invalid channel bit count for RGB: {d}", .{self.bit_count}),
            };
        } else {
            try self.readInfoHeader();
        }
        var bitmask_extra: usize = 0;
        if (self.image_type == .bitfields16 or self.image_type == .bitfields32) {
            try self.readBitmasks();
            if (self.header_type == .info or self.header_type == .v4 or self.header_type == .v5) bitmask_extra = 12;
        }
        r.seek(header_end + bitmask_extra);
        switch (self.image_type) {
            .palette, .rle4, .rle8 => try self.readPalette(),
            else => {},
        }
        if (self.no_file_header) self.data_offset = r.pos;
    }

    fn readInfoHeader(self: *Decoder) error{DecodeFailed}!void {
        const r = &self.r;
        const msg = r.msg;
        self.width = try r.le(i32);
        self.height = try r.le(i32);
        if (self.width < 0) return fmtErr(msg, "Negative width ({d})", .{self.width});
        if (self.width > 0xffff or self.height > 0xffff)
            return fmtErr(msg, "Image too large (one of ({d}, {d}) > soft limit of 65535)", .{ self.width, self.height });
        if (self.height == std.math.minInt(i32)) return fmtErr(msg, "Invalid height", .{});
        if (self.height < 0) {
            self.height = -self.height;
            self.top_down = true;
        }
        try self.checkOverflow();
        if (try r.le(u16) != 1) return fmtErr(msg, "More than one plane", .{});
        self.bit_count = try r.le(u16);
        const compression = try r.le(u32);
        if (self.top_down and compression != 0 and compression != 3)
            return fmtErr(msg, "Invalid image type {d} for top-down image.", .{compression});
        const bc = self.bit_count;
        self.image_type = switch (compression) {
            0 => switch (bc) {
                1, 2, 4, 8 => .palette,
                16 => .rgb16,
                24 => .rgb24,
                32 => if (self.add_alpha) .rgba32 else .rgb32,
                else => return fmtErr(msg, "Invalid channel bit count for RGB: {d}", .{bc}),
            },
            1 => if (bc == 8) .rle8 else return fmtErr(msg, "Invalid channel bit count for RLE8: {d}", .{bc}),
            2 => if (bc == 4) .rle4 else return fmtErr(msg, "Invalid channel bit count for RLE4: {d}", .{bc}),
            3 => switch (bc) {
                16 => .bitfields16,
                32 => .bitfields32,
                else => return fmtErr(msg, "Invalid channel bit count for bitfields: {d}", .{bc}),
            },
            4 => return unsupported(msg, "JPEG compression", .{}),
            5 => return unsupported(msg, "PNG compression", .{}),
            11...13 => return unsupported(msg, "CMYK format", .{}),
            else => return fmtErr(msg, "Unknown image compression type {d}", .{compression}),
        };
        _ = try r.le(u32);
        _ = try r.le(u32);
        _ = try r.le(u32);
        self.colors_used = try r.le(u32);
        _ = try r.le(u32);
    }

    fn readBitmasks(self: *Decoder) error{DecodeFailed}!void {
        const r = &self.r;
        const rm = try r.le(u32);
        const gm = try r.le(u32);
        const bm = try r.le(u32);
        const am: u32 = switch (self.header_type) {
            .v3, .v4, .v5 => try r.le(u32),
            else => 0,
        };
        const max_len: u32 = if (self.image_type == .bitfields16) 16 else 32;
        const bf: Bitfields = .{
            .r = try Bitfield.fromMask(rm, max_len, r.msg),
            .g = try Bitfield.fromMask(gm, max_len, r.msg),
            .b = try Bitfield.fromMask(bm, max_len, r.msg),
            .a = try Bitfield.fromMask(am, max_len, r.msg),
        };
        if (bf.r.len == 0 or bf.g.len == 0 or bf.b.len == 0) return fmtErr(r.msg, "Missing {d}-bit bitfield mask", .{max_len});
        self.bitfields = bf;
        if (am != 0) self.add_alpha = true;
    }

    fn readPalette(self: *Decoder) error{DecodeFailed}!void {
        const r = &self.r;
        const bpc: usize = if (self.header_type == .core) 3 else 4;
        const max_colors: u64 = @as(u64, 1) << @intCast(@min(self.bit_count, 63));
        const size: usize = if (self.colors_used == 0) @intCast(max_colors) else blk: {
            if (self.colors_used > max_colors)
                return fmtErr(r.msg, "Palette size {d} exceeds maximum size for BMP with bit count of {d}", .{ self.colors_used, self.bit_count });
            break :blk self.colors_used;
        };
        const length = size * bpc;
        const max_length = 256 * bpc;
        var buf: [256 * 4]u8 = @splat(0);
        const take = @min(length, max_length);
        @memcpy(buf[0..take], try r.bytes(take));
        if (length > max_length) r.pos += length - max_length;
        for (&self.palette, 0..) |*p, i| p.* = .{ buf[bpc * i + 2], buf[bpc * i + 1], buf[bpc * i] };
    }

    pub fn colorType(self: *const Decoder) image.ColorType {
        return if (self.add_alpha) .Rgba8 else .Rgb8;
    }

    /// Reads the pixels into `buf` (zeroed, width * height * channels).
    pub fn readImageData(self: *Decoder, buf: []u8) error{DecodeFailed}!void {
        switch (self.image_type) {
            .palette => try self.readPalettized(buf),
            .rgb16 => try self.read16(buf, rgb555),
            .rgb24 => try self.readFullBytes(buf, .rgb24),
            .rgb32 => try self.readFullBytes(buf, .rgb32),
            .rgba32 => try self.readFullBytes(buf, .rgba32),
            .rle8, .rle4 => try self.readRle(buf),
            .bitfields16 => try self.read16(buf, self.bitfields.?),
            .bitfields32 => {
                const bf = self.bitfields.?;
                if (bf.eql(rgb888)) {
                    try self.readFullBytes(buf, .format888);
                } else if (bf.eql(rgba8888)) {
                    try self.readFullBytes(buf, .rgba32);
                } else {
                    try self.read32(buf, bf);
                }
            },
        }
    }

    const Rows = struct {
        buf: []u8,
        stride: usize,
        height: usize,
        top_down: bool,
        i: usize = 0,

        fn next(self: *Rows) ?[]u8 {
            if (self.i >= self.height) return null;
            const y = if (self.top_down) self.i else self.height - 1 - self.i;
            self.i += 1;
            return self.buf[y * self.stride ..][0..self.stride];
        }
    };

    fn rows(self: *const Decoder, buf: []u8) Rows {
        return .{ .buf = buf, .stride = @as(usize, @intCast(self.width)) * self.channels(), .height = @intCast(self.height), .top_down = self.top_down };
    }

    fn readPalettized(self: *Decoder, buf: []u8) error{DecodeFailed}!void {
        const ch = self.channels();
        const width: usize = @intCast(self.width);
        const row_bytes: usize = @intCast(@divTrunc(@as(i64, self.bit_count) * self.width + 31, 32) * 4);
        self.r.seek(self.data_offset);
        if (ch == 4) {
            var i: usize = 3;
            while (i < buf.len) : (i += 4) buf[i] = 0xff;
        }
        var it = self.rows(buf);
        while (it.next()) |row| {
            const indices = try self.r.bytes(row_bytes);
            var x: usize = 0;
            switch (self.bit_count) {
                1 => for (indices) |idx| {
                    var bit: u8 = 0x80;
                    while (bit != 0) : (bit >>= 1) {
                        if (x >= width) break;
                        self.setPixel(row, ch, x, @intFromBool(idx & bit != 0));
                        x += 1;
                    }
                    if (x >= width) break;
                },
                2 => for (indices) |idx| {
                    inline for (.{ 6, 4, 2, 0 }) |s| {
                        if (x < width) {
                            self.setPixel(row, ch, x, (idx >> s) & 3);
                            x += 1;
                        }
                    }
                    if (x >= width) break;
                },
                4 => for (indices) |idx| {
                    if (x < width) {
                        self.setPixel(row, ch, x, idx >> 4);
                        x += 1;
                    }
                    if (x < width) {
                        self.setPixel(row, ch, x, idx & 0xf);
                        x += 1;
                    }
                    if (x >= width) break;
                },
                8 => for (indices[0..@min(width, indices.len)], 0..) |idx, i| self.setPixel(row, ch, i, idx),
                else => unreachable,
            }
        }
    }

    inline fn setPixel(self: *const Decoder, row: []u8, ch: usize, x: usize, idx: u8) void {
        const c = self.palette[idx];
        row[x * ch] = c[0];
        row[x * ch + 1] = c[1];
        row[x * ch + 2] = c[2];
    }

    fn read16(self: *Decoder, buf: []u8, bf: Bitfields) error{DecodeFailed}!void {
        const ch = self.channels();
        const pad: usize = @as(usize, @intCast(self.width)) % 2 * 2;
        self.r.seek(self.data_offset);
        var it = self.rows(buf);
        while (it.next()) |row| {
            var i: usize = 0;
            while (i < row.len) : (i += ch) {
                const data: u32 = try self.r.le(u16);
                row[i] = bf.r.read(data);
                row[i + 1] = bf.g.read(data);
                row[i + 2] = bf.b.read(data);
                if (ch == 4) row[i + 3] = if (bf.a.len != 0) bf.a.read(data) else 0xff;
            }
            try self.r.skip(pad);
        }
    }

    fn read32(self: *Decoder, buf: []u8, bf: Bitfields) error{DecodeFailed}!void {
        const ch = self.channels();
        self.r.seek(self.data_offset);
        var it = self.rows(buf);
        while (it.next()) |row| {
            var i: usize = 0;
            while (i < row.len) : (i += ch) {
                const data = try self.r.le(u32);
                row[i] = bf.r.read(data);
                row[i + 1] = bf.g.read(data);
                row[i + 2] = bf.b.read(data);
                if (ch == 4) row[i + 3] = if (bf.a.len != 0) bf.a.read(data) else 0xff;
            }
        }
    }

    const FullBytes = enum { rgb24, rgb32, rgba32, format888 };

    fn readFullBytes(self: *Decoder, buf: []u8, format: FullBytes) error{DecodeFailed}!void {
        const ch = self.channels();
        const width: usize = @intCast(self.width);
        const pad: usize = if (format == .rgb24) (4 - (width * 3) % 4) % 4 else 0;
        self.r.seek(self.data_offset);
        var it = self.rows(buf);
        const row_in = width * @as(usize, if (format == .rgb24) 3 else 4) + pad;
        while (it.next()) |row| {
            // A whole row in the input: one bounds check, then a plain
            // swizzle. (Otherwise pixel by pixel, to fail where image-rs does.)
            if (self.r.remaining().len >= row_in) {
                const src = self.r.bytes(row_in) catch unreachable;
                switch (format) {
                    inline else => |f| if (ch == 4) swizzleRow(f, 4, row, src) else swizzleRow(f, 3, row, src),
                }
                continue;
            }
            var i: usize = 0;
            while (i < row.len) : (i += ch) {
                if (format == .format888) try self.r.skip(1);
                const p = try self.r.bytes(3);
                row[i] = p[2];
                row[i + 1] = p[1];
                row[i + 2] = p[0];
                if (format == .rgb32) try self.r.skip(1);
                if (format == .rgba32) {
                    row[i + 3] = try self.r.byte();
                } else if (ch == 4) row[i + 3] = 0xff;
            }
            try self.r.skip(pad);
        }
    }

    /// One row of `readFullBytes`: BGR(x/A) in, RGB(A) out.
    inline fn swizzleRow(comptime format: FullBytes, comptime ch: usize, row: []u8, src: []const u8) void {
        const in_px = if (format == .rgb24) 3 else 4;
        // (format888 skips the first byte of each pixel, the others the last.)
        const off = if (format == .format888) 1 else 0;
        for (0..row.len / ch) |x| {
            const p = src[x * in_px ..][0..in_px];
            const o = row[x * ch ..][0..ch];
            o[0] = p[off + 2];
            o[1] = p[off + 1];
            o[2] = p[off];
            if (ch == 4) o[3] = if (format == .rgba32) p[3] else 0xff;
        }
    }

    fn readRle(self: *Decoder, buf: []u8) error{DecodeFailed}!void {
        const r = &self.r;
        r.seek(self.data_offset);
        const ch = self.channels();
        const rle4 = self.image_type == .rle4;
        var it = self.rows(buf);
        const width: usize = @intCast(self.width);
        while (it.next()) |first_row| {
            var row = first_row;
            var px: usize = 0; // the pixel iterator's position in `row`
            var x: usize = 0;
            while (true) {
                const control = try r.byte();
                if (control == 0) {
                    const op = try r.byte();
                    switch (op) {
                        0 => { // end of row
                            @memset(row[px * ch ..], 0);
                            break;
                        },
                        1 => { // end of file
                            @memset(row[px * ch ..], 0);
                            while (it.next()) |rest| @memset(rest, 0);
                            return;
                        },
                        2 => { // delta
                            const xd = try r.byte();
                            const yd = try r.byte();
                            if (yd > 0) {
                                @memset(row[px * ch ..], 0);
                                for (1..yd) |_| @memset(it.next() orelse return corruptRle(r.msg), 0);
                                row = it.next() orelse return corruptRle(r.msg);
                                px = 0;
                                if (x > width) return corruptRle(r.msg);
                                @memset(row[0 .. x * ch], 0);
                                px = x;
                            }
                            if (px + xd > width) return corruptRle(r.msg);
                            @memset(row[px * ch ..][0 .. @as(usize, xd) * ch], 0);
                            px += xd;
                            x += xd;
                        },
                        else => { // absolute run
                            var length: usize = op;
                            if (rle4) length = (length + 1) / 2;
                            length += length & 1;
                            if (r.data.len - @min(r.pos, r.data.len) < length) return util.fail(r.msg, "unexpected end of file", .{});
                            const indices = try r.bytes(length);
                            if (rle4) {
                                var n: usize = op;
                                outer: for (indices) |idx| {
                                    for ([_]u8{ idx >> 4, idx & 0xf }) |v| {
                                        if (n == 0) break :outer;
                                        if (px >= width) return corruptRle(r.msg);
                                        self.setPixel(row, ch, px, v);
                                        px += 1;
                                        n -= 1;
                                    }
                                }
                            } else {
                                for (indices[0..@min(op, indices.len)]) |idx| {
                                    if (px >= width) return corruptRle(r.msg);
                                    self.setPixel(row, ch, px, idx);
                                    px += 1;
                                }
                            }
                            x += op;
                        },
                    }
                } else {
                    const index = try r.byte();
                    if (rle4) {
                        var n: usize = control;
                        while (n > 0) {
                            for ([_]u8{ index >> 4, index & 0xf }) |v| {
                                if (n == 0) break;
                                if (px >= width) return corruptRle(r.msg);
                                self.setPixel(row, ch, px, v);
                                px += 1;
                                n -= 1;
                            }
                        }
                    } else {
                        const n = @min(@as(usize, control), width - px);
                        for (0..n) |_| {
                            self.setPixel(row, ch, px, index);
                            px += 1;
                        }
                    }
                    x += control;
                }
            }
        }
    }
};

fn corruptRle(msg: *Message) error{DecodeFailed} {
    return fmtErr(msg, "Corrupt RLE data", .{});
}

pub fn decode(data: []const u8, msg: *Message) util.DecodeError!Image {
    var d = try Decoder.init(data, msg, false);
    // (The direct-colour readers write every byte of every row; the
    // others can leave pixels out.)
    const full = switch (d.image_type) {
        .rgb16, .rgb24, .rgb32, .rgba32, .bitfields16, .bitfields32 => true,
        .palette, .rle8, .rle4 => false,
    };
    var img = if (full)
        try util.newImage(@intCast(d.width), @intCast(d.height), d.colorType(), msg)
    else
        try util.newImageZeroed(@intCast(d.width), @intCast(d.height), d.colorType(), msg);
    errdefer img.deinit();
    try d.readImageData(img.data);
    return img;
}

/// `img` is L8, La8, Rgb8 or Rgba8 (`formats.encode` converts).
pub fn encode(img: Image, msg: *Message) util.EncodeError![]u8 {
    _ = msg;
    const dib: u32, const px: u32, const palette_colors: u32 = switch (img.color) {
        .Rgb8 => .{ 40, 3, 0 },
        .Rgba8 => .{ 108, 4, 0 },
        .L8, .La8 => .{ 40, 1, 256 },
        else => unreachable,
    };
    const w = img.width;
    const h = img.height;
    const padded_row = std.mem.alignForward(u64, @as(u64, w) * px, 4);
    const image_size: u32 = @intCast(padded_row * h);
    const pad: usize = @intCast(padded_row - @as(u64, w) * px);
    const data_offset = 14 + dib + palette_colors * 4;
    var out = try util.Writer.initCapacity(data_offset + image_size);
    errdefer out.deinit();
    try out.write("BM");
    try out.le(u32, data_offset + image_size);
    try out.le(u32, 0);
    try out.le(u32, data_offset);
    try out.le(u32, dib);
    try out.le(i32, @bitCast(w));
    try out.le(i32, @bitCast(h));
    try out.le(u16, 1);
    try out.le(u16, @intCast(px * 8));
    try out.le(u32, if (dib >= 108) 3 else 0);
    try out.le(u32, image_size);
    try out.le(i32, 0);
    try out.le(i32, 0);
    try out.le(u32, palette_colors);
    try out.le(u32, 0);
    if (dib >= 108) {
        try out.le(u32, 0xff << 16);
        try out.le(u32, 0xff << 8);
        try out.le(u32, 0xff);
        try out.le(u32, 0xff << 24);
        try out.le(u32, 0x7352_4742);
        for (0..12) |_| try out.le(u32, 0);
    }
    if (palette_colors > 0) {
        for (0..256) |v| try out.write(&.{ @intCast(v), @intCast(v), @intCast(v), 0 });
    }
    // The pixel rows, bottom-up, written in place: the buffer was sized
    // for the whole file up front.
    std.debug.assert(out.len() == data_offset);
    out.list.items.len = data_offset + image_size;
    const dst_all = out.list.items[data_offset..];
    const bpp = img.color.bytesPerPixel();
    const stride = img.stride();
    const row_out: usize = @intCast(padded_row);
    for (0..h) |r| {
        const row = img.data[(h - 1 - r) * stride ..][0..stride];
        const dst = dst_all[r * row_out ..][0..row_out];
        switch (img.color) {
            .Rgba8 => for (std.mem.bytesAsSlice(u32, dst[0..stride]), std.mem.bytesAsSlice(u32, row)) |*d, s| {
                // RGBA -> BGRA (byte order, whatever the host's).
                const v = std.mem.littleToNative(u32, s);
                d.* = std.mem.nativeToLittle(u32, (v & 0xff00ff00) | ((v & 0xff) << 16) | ((v >> 16) & 0xff));
            },
            .Rgb8 => {
                var i: usize = 0;
                while (i < stride) : (i += 3) {
                    dst[i] = row[i + 2];
                    dst[i + 1] = row[i + 1];
                    dst[i + 2] = row[i];
                }
            },
            else => for (dst[0..w], 0..) |*d, x| {
                d.* = row[x * bpp];
            },
        }
        @memset(dst[row_out - pad ..], 0);
    }
    return out.finish();
}

test "bmp: round trips" {
    var msg: Message = .{};
    inline for (.{ image.ColorType.Rgb8, .Rgba8, .L8 }) |color| {
        var img = try Image.init(5, 3, color);
        defer img.deinit();
        for (img.data, 0..) |*b, i| b.* = @truncate(i * 7);
        const out = try encode(img, &msg);
        defer util.alloc.free(out);
        var back = try decode(out, &msg);
        defer back.deinit();
        if (color == .L8) {
            try std.testing.expectEqual(image.ColorType.Rgb8, back.color);
            try std.testing.expectEqual(img.data[4], back.data[12]);
        } else {
            try std.testing.expectEqual(color, back.color);
            try std.testing.expectEqualSlices(u8, img.data, back.data);
        }
    }
}
