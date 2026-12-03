//! PNM (PBM, PGM, PPM, PAM): image-rs 0.25 `codecs::pnm`. Decodes P1..P7
//! (ASCII and binary, any maxval, rescaled to 8 or 16 bits as image-rs
//! does); encodes PAM (`P7`), the subtype `DynamicImage::write_to` picks.

const std = @import("std");
const util = @import("util.zig");
const image = @import("../image.zig");
const codecs = @import("../codecs.zig");
const Image = image.Image;
const ColorType = image.ColorType;
const Message = codecs.Message;

const ws = " \t\n\r\x0b\x0c";

fn isSep(c: u8) bool {
    return std.mem.indexOfScalar(u8, ws, c) != null;
}

const Tuple = enum { pbm_bit, bw_bit, bw_alpha_bit, gray8, gray_alpha8, gray16, gray_alpha16, rgb8, rgba8, rgb16, rgba16 };

const Decoder = struct {
    r: util.Reader,

    fn format(self: *Decoder, comptime fmt: []const u8, args: anytype) error{DecodeFailed} {
        return util.fail(self.r.msg, "Format error decoding Pnm: " ++ fmt, args);
    }

    fn unexpectedEof(self: *Decoder) error{DecodeFailed} {
        return util.fail(self.r.msg, "unexpected end of file", .{});
    }

    /// `read_next_u32`: skips whitespace and `#` comments (up to the end of
    /// the line), reads decimal digits up to the next whitespace.
    fn nextU32(self: *Decoder) error{DecodeFailed}!u32 {
        var enabled = true;
        var value: u32 = 0;
        var found = false;
        while (self.r.pos < self.r.data.len) {
            const c = self.r.data[self.r.pos];
            self.r.pos += 1;
            const cur = enabled and c != '#';
            enabled = cur or c == '\r' or c == '\n';
            if (!cur) continue;
            if (isSep(c)) {
                if (found) break;
                continue;
            }
            if (c >= 0x80) return self.format("Non-ASCII character 0x{X:0>2} in header", .{c});
            if (c < '0' or c > '9') return self.format("Non-ASCII-digit character when parsing number in number in preamble", .{});
            value = std.math.mul(u32, value, 10) catch return self.format("Overflow when parsing integer in number in preamble", .{});
            value = std.math.add(u32, value, c - '0') catch return self.format("Overflow when parsing integer in number in preamble", .{});
            found = true;
        }
        if (!found) return self.unexpectedEof();
        return value;
    }

    fn nextLine(self: *Decoder) []const u8 {
        const rest = self.r.remaining();
        const end = std.mem.indexOfScalar(u8, rest, '\n');
        self.r.pos += if (end) |e| e + 1 else rest.len;
        return rest[0 .. end orelse rest.len];
    }
};

const Header = struct {
    width: u32,
    height: u32,
    maxval: u32,
    tuple: Tuple,
    ascii: bool,
};

fn rustParseU32(s: []const u8) union(enum) { ok: u32, err: []const u8 } {
    if (s.len == 0) return .{ .err = "cannot parse integer from empty string" };
    var digits = s;
    if (digits[0] == '+') digits = digits[1..];
    if (digits.len == 0) return .{ .err = "invalid digit found in string" };
    var v: u32 = 0;
    var overflow = false;
    for (digits) |c| {
        if (c < '0' or c > '9') return .{ .err = "invalid digit found in string" };
        if (!overflow) {
            v = std.math.mul(u32, v, 10) catch blk: {
                overflow = true;
                break :blk 0;
            };
            v = std.math.add(u32, v, c - '0') catch blk: {
                overflow = true;
                break :blk 0;
            };
        }
    }
    if (overflow) return .{ .err = "number too large to fit in target type" };
    return .{ .ok = v };
}

/// Rust's `{:?}` of an ASCII string.
fn debugStr(buf: []u8, s: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeByte('"') catch {};
    for (s) |c| switch (c) {
        '"' => w.writeAll("\\\"") catch {},
        '\\' => w.writeAll("\\\\") catch {},
        '\n' => w.writeAll("\\n") catch {},
        '\r' => w.writeAll("\\r") catch {},
        '\t' => w.writeAll("\\t") catch {},
        0...8, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => w.print("\\u{{{x}}}", .{c}) catch {},
        else => w.writeByte(c) catch {},
    };
    w.writeByte('"') catch {};
    return w.buffered();
}

fn optDebug(buf: []u8, v: ?u32) []const u8 {
    return if (v) |x| std.fmt.bufPrint(buf, "Some({d})", .{x}) catch buf else "None";
}

fn readPamHeader(d: *Decoder) error{DecodeFailed}!Header {
    if (d.r.pos >= d.r.data.len) return d.unexpectedEof();
    const first = d.r.data[d.r.pos];
    d.r.pos += 1;
    if (first != '\n') return d.format("Expected newline after P7 magic, got 0x{X:0>2}", .{first});
    var height: ?u32 = null;
    var width: ?u32 = null;
    var depth: ?u32 = null;
    var maxval: ?u32 = null;
    var tupl_buf: [128]u8 = undefined;
    var tupl_len: usize = 0;
    var has_tupl = false;
    var dbg: [96]u8 = undefined;
    while (true) {
        const line = d.nextLine();
        if (line.len == 0) return d.format("Unexpected end of PNM header", .{});
        if (line[0] == '#') continue;
        for (line) |c| if (c >= 0x80) return d.format("Non-ASCII line in PAM header", .{});
        // (image-rs splits the left-trimmed line at the first whitespace
        // of the untrimmed one.)
        const trimmed = std.mem.trimStart(u8, line, ws);
        const split = @min(std.mem.indexOfAny(u8, line, ws) orelse line.len, trimmed.len);
        const ident = trimmed[0..split];
        const rest = trimmed[split..];
        const Field = struct { []const u8, *?u32 };
        const fields = [_]Field{ .{ "HEIGHT", &height }, .{ "WIDTH", &width }, .{ "DEPTH", &depth }, .{ "MAXVAL", &maxval } };
        if (std.mem.eql(u8, ident, "ENDHDR")) break;
        if (std.mem.eql(u8, ident, "TUPLTYPE")) {
            const id = std.mem.trim(u8, rest, ws);
            if (has_tupl and tupl_len < tupl_buf.len) {
                tupl_buf[tupl_len] = ' ';
                tupl_len += 1;
            }
            const n = @min(id.len, tupl_buf.len - tupl_len);
            @memcpy(tupl_buf[tupl_len..][0..n], id[0..n]);
            tupl_len += n;
            has_tupl = true;
            continue;
        }
        for (fields) |f| {
            if (!std.mem.eql(u8, ident, f[0])) continue;
            if (f[1].* != null) return d.format("Duplicate {s} line", .{f[0]});
            switch (rustParseU32(std.mem.trim(u8, rest, ws))) {
                .ok => |v| f[1].* = v,
                .err => |e| return d.format("Error parsing {s} as {s}: {s}", .{ debugStr(&dbg, rest), f[0], e }),
            }
            break;
        } else return d.format("Unknown header line with identifier {s}", .{debugStr(&dbg, ident)});
    }
    if (height == null or width == null or depth == null or maxval == null) {
        var b: [4][16]u8 = undefined;
        return d.format("Missing header line: have height={s}, width={s}, depth={s}, maxval={s}", .{ optDebug(&b[0], height), optDebug(&b[1], width), optDebug(&b[2], depth), optDebug(&b[3], maxval) });
    }
    const h: Header = .{ .width = width.?, .height = height.?, .maxval = maxval.?, .tuple = undefined, .ascii = false };
    const dep = depth.?;
    const m = h.maxval;
    if (m == 0) return d.format("Image MAXVAL is zero", .{});
    const tt = tupl_buf[0..tupl_len];
    const tuple: Tuple = if (!has_tupl) switch (dep) {
        1 => .gray8,
        2 => .gray_alpha8,
        3 => .rgb8,
        4 => .rgba8,
        else => return d.format("Tuple type not recognized", .{}),
    } else if (std.mem.eql(u8, tt, "BLACKANDWHITE")) blk: {
        if (m == 1 and dep == 1) break :blk .bw_bit;
        return d.format("Invalid depth ({d}) or maxval ({d}) for tuple type BLACKANDWHITE", .{ dep, m });
    } else if (std.mem.eql(u8, tt, "GRAYSCALE")) blk: {
        if (dep == 1 and m <= 0xff) break :blk .gray8;
        if (dep <= 1 and m <= 0xffff) break :blk .gray16;
        return d.format("Invalid depth ({d}) or maxval ({d}) for tuple type GRAYSCALE", .{ dep, m });
    } else if (std.mem.eql(u8, tt, "RGB")) blk: {
        if (dep == 3 and m <= 0xff) break :blk .rgb8;
        if (dep == 3 and m <= 0xffff) break :blk .rgb16;
        return d.format("Invalid depth ({d}) for tuple type RGB", .{dep});
    } else if (std.mem.eql(u8, tt, "BLACKANDWHITE_ALPHA")) blk: {
        if (dep == 2 and m == 1) break :blk .bw_alpha_bit;
        return d.format("Invalid depth ({d}) or maxval ({d}) for tuple type BLACKANDWHITE_ALPHA", .{ dep, m });
    } else if (std.mem.eql(u8, tt, "GRAYSCALE_ALPHA")) blk: {
        if (dep == 2 and m <= 0xff) break :blk .gray_alpha8;
        if (dep == 2 and m <= 0xffff) break :blk .gray_alpha16;
        return d.format("Invalid depth ({d}) for tuple type GRAYSCALE_ALPHA", .{dep});
    } else if (std.mem.eql(u8, tt, "RGB_ALPHA")) blk: {
        if (dep == 4 and m <= 0xff) break :blk .rgba8;
        if (dep == 4 and m <= 0xffff) break :blk .rgba16;
        return d.format("Invalid depth ({d}) for tuple type RGB_ALPHA", .{dep});
    } else return util.fail(d.r.msg, "The decoder for Pnm does not support the format features Tuple type {s}", .{debugStr(&dbg, tt)});
    var out = h;
    out.tuple = tuple;
    return out;
}

pub fn decode(data: []const u8, msg: *Message) util.DecodeError!Image {
    var d: Decoder = .{ .r = .{ .data = data, .msg = msg } };
    const magic = try d.r.bytes(2);
    if (magic[0] != 'P' or magic[1] < '1' or magic[1] > '7')
        return d.format("Expected magic constant for PNM: P1..P7, got [0x{X:0>2}, 0x{X:0>2}]", .{ magic[0], magic[1] });
    const kind = magic[1];
    var h: Header = undefined;
    if (kind == '7') {
        h = try readPamHeader(&d);
    } else {
        h.ascii = kind <= '3';
        h.width = try d.nextU32();
        h.height = try d.nextU32();
        const sub = (kind - '1') % 3; // 0 bitmap, 1 graymap, 2 pixmap
        if (sub == 0) {
            h.maxval = 1;
            h.tuple = .pbm_bit;
        } else {
            h.maxval = try d.nextU32();
            if (h.maxval == 0) return d.format("Image MAXVAL is zero", .{});
            if (h.maxval > 0xffff) return d.format("Image MAXVAL exceeds 65535: {d}", .{h.maxval});
            h.tuple = if (sub == 1)
                (if (h.maxval <= 0xff) .gray8 else .gray16)
            else
                (if (h.maxval <= 0xff) .rgb8 else .rgb16);
        }
    }
    const color: ColorType, const components: usize = switch (h.tuple) {
        .pbm_bit, .bw_bit, .gray8 => .{ .L8, 1 },
        .bw_alpha_bit, .gray_alpha8 => .{ .La8, 2 },
        .gray16 => .{ .L16, 1 },
        .gray_alpha16 => .{ .La16, 2 },
        .rgb8 => .{ .Rgb8, 3 },
        .rgba8 => .{ .Rgba8, 4 },
        .rgb16 => .{ .Rgb16, 3 },
        .rgba16 => .{ .Rgba16, 4 },
    };
    _ = components;
    var img = try util.newImage(h.width, h.height, color, msg);
    errdefer img.deinit();
    const buf = img.data;
    const wide = color.sampleBytes() == 2;
    switch (h.tuple) {
        .pbm_bit => if (h.ascii) {
            for (buf) |*b| {
                while (true) {
                    if (d.r.pos >= data.len) return d.format("Not enough data was provided to the Decoder to decode the image", .{});
                    const c = data[d.r.pos];
                    d.r.pos += 1;
                    switch (c) {
                        '\t', '\n', 0x0b, 0x0c, '\r', ' ' => continue,
                        '0' => b.* = 255,
                        '1' => b.* = 0,
                        else => return d.format("Unexpected character 0x{X:0>2} within sample raster", .{c}),
                    }
                    break;
                }
            }
        } else {
            const w: usize = h.width;
            const line = (w + 7) / 8;
            const packed_bytes = try d.r.bytes(line * h.height);
            for (0..h.height) |y| for (0..w) |x| {
                const v = (packed_bytes[y * line + x / 8] >> @intCast(7 - x % 8)) & 1;
                buf[y * w + x] = 1 - v;
            };
        },
        else => if (h.ascii) {
            if (wide) {
                const s = img.samples(u16);
                for (s) |*v| v.* = try asciiSample(&d, u16);
            } else {
                for (buf) |*v| v.* = try asciiSample(&d, u8);
            }
        } else {
            @memcpy(buf, try d.r.bytes(buf.len));
            if (wide) {
                for (img.samples(u16)) |*v| v.* = std.mem.bigToNative(u16, v.*);
            }
            if (h.tuple == .bw_bit or h.tuple == .bw_alpha_bit) {
                for (buf) |v| if (v > 1) return d.format("Sample value {d} outside of bounds", .{v});
            }
        },
    }
    // Rescale to the full range of the sample type.
    const target: u32 = if (wide) 0xffff else 0xff;
    if (h.maxval != target) {
        const factor = @as(f32, @floatFromInt(target)) / @as(f32, @floatFromInt(h.maxval));
        if (wide) {
            for (img.samples(u16)) |*v| v.* = satCast(u16, @round(@as(f32, @floatFromInt(v.*)) * factor));
        } else {
            for (buf) |*v| v.* = satCast(u8, @round(@as(f32, @floatFromInt(v.*)) * factor));
        }
    }
    return img;
}

/// Rust's saturating `f32 as uN`.
fn satCast(comptime T: type, v: f32) T {
    if (!(v > 0)) return 0;
    if (v >= @as(f32, @floatFromInt(std.math.maxInt(T)))) return std.math.maxInt(T);
    return @intFromFloat(v);
}

/// `read_separated_ascii`.
fn asciiSample(d: *Decoder, comptime T: type) error{DecodeFailed}!T {
    const data = d.r.data;
    while (d.r.pos < data.len and isSep(data[d.r.pos])) d.r.pos += 1;
    var v: u16 = 0;
    var any = false;
    while (d.r.pos < data.len) {
        const c = data[d.r.pos];
        d.r.pos += 1;
        if (isSep(c)) break;
        if (c < '0' or c > '9') return d.format("Non-ASCII-digit character when parsing number in sample", .{});
        v = std.math.mul(u16, v, 10) catch return d.format("Overflow when parsing integer in sample", .{});
        v = std.math.add(u16, v, c - '0') catch return d.format("Overflow when parsing integer in sample", .{});
        any = true;
    }
    if (!any) return d.format("Not enough data was provided to the Decoder to decode the image", .{});
    return std.math.cast(T, v) orelse d.format("Overflow when parsing integer in sample", .{});
}

/// `PnmEncoder` with the dynamic header strategy: always PAM.
pub fn encode(img: Image, msg: *Message) util.EncodeError![]u8 {
    const maxval: u32, const tupl: []const u8 = switch (img.color) {
        .L8 => .{ 0xff, "GRAYSCALE" },
        .L16 => .{ 0xffff, "GRAYSCALE" },
        .La8 => .{ 0xff, "GRAYSCALE_ALPHA" },
        .La16 => .{ 0xffff, "GRAYSCALE_ALPHA" },
        .Rgb8 => .{ 0xff, "RGB" },
        .Rgb16 => .{ 0xffff, "RGB" },
        .Rgba8 => .{ 0xff, "RGB_ALPHA" },
        .Rgba16 => .{ 0xffff, "RGB_ALPHA" },
        .Rgb32F, .Rgba32F => {
            util.unsupportedColor(msg, "Pnm", util.colorDebug(img.color));
            return error.EncodeFailed;
        },
    };
    // (image-rs' PAM header check has no GRAYSCALE_ALPHA + La16 case.)
    if (img.color == .La16) return util.failEnc(msg, "The parameter is malformed: Invalid color type for selected PAM color type", .{});
    var w = try util.Writer.initCapacity(img.data.len + 80);
    errdefer w.deinit();
    try w.print("P7\nWIDTH {d}\nHEIGHT {d}\nDEPTH {d}\nMAXVAL {d}\nTUPLTYPE {s}\nENDHDR\n", .{ img.width, img.height, img.color.channels(), maxval, tupl });
    if (img.color.sampleBytes() == 2) {
        for (img.samples(u16)) |v| try w.int(u16, v, .big);
    } else {
        try w.write(img.data);
    }
    return w.finish();
}

test "pnm: PAM round trip and P1/P2 decode" {
    var img = try Image.init(3, 2, .Rgb16);
    defer img.deinit();
    for (img.samples(u16), 0..) |*v, i| v.* = @intCast(i * 3000);
    var msg: Message = .{};
    const out = try encode(img, &msg);
    defer util.alloc.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "P7\nWIDTH 3\nHEIGHT 2\nDEPTH 3\nMAXVAL 65535\nTUPLTYPE RGB\nENDHDR\n"));
    var back = try decode(out, &msg);
    defer back.deinit();
    try std.testing.expectEqual(ColorType.Rgb16, back.color);
    try std.testing.expectEqualSlices(u8, img.data, back.data);

    var p1 = try decode("P1\n# c\n3 1\n0 1 0", &msg);
    defer p1.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 255 }, p1.data);
    var p2 = try decode("P2 2 1 15 15 3", &msg);
    defer p2.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 255, 51 }, p2.data);
    try std.testing.expectError(error.DecodeFailed, decode("P6", &msg));
    try std.testing.expectEqualStrings("unexpected end of file", msg.slice());
}
