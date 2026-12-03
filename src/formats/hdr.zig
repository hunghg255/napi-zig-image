//! Radiance HDR: image-rs 0.25 `codecs::hdr` (strict mode, as
//! `load_from_memory` uses it). Decodes old and new run-length encodings to
//! RGB32F.

const std = @import("std");
const util = @import("util.zig");
const image = @import("../image.zig");
const codecs = @import("../codecs.zig");
const Image = image.Image;
const Message = codecs.Message;

fn fmtErr(msg: *Message, comptime fmt: []const u8, args: anytype) error{DecodeFailed} {
    return util.fail(msg, "Format error decoding Hdr: " ++ fmt, args);
}

const ws = " \t\n\r\x0b\x0c";

/// `read_line_u8`: null at the end of the input with nothing read.
fn readLine(r: *util.Reader) ?[]const u8 {
    const rest = r.remaining();
    if (rest.len == 0) return null;
    const end = std.mem.indexOfScalar(u8, rest, '\n');
    r.pos += if (end) |e| e + 1 else rest.len;
    return rest[0 .. end orelse rest.len];
}

/// Rust's `str::parse::<f32>` acceptance (close enough: decimal and
/// exponent forms, inf / nan).
fn parseF32(s: []const u8) ?f32 {
    if (s.len == 0) return null;
    for (s) |c| if (c == '_' or c == 'x' or c == 'X' or c == 'p' or c == 'P') return null;
    return std.fmt.parseFloat(f32, s) catch null;
}

fn floatErr(s: []const u8) []const u8 {
    return if (s.len == 0) "cannot parse float from empty string" else "invalid float literal";
}

fn intErr(s: []const u8) []const u8 {
    if (s.len == 0) return "cannot parse integer from empty string";
    const digits = if (s[0] == '+') s[1..] else s;
    if (digits.len == 0) return "invalid digit found in string";
    for (digits) |c| if (c < '0' or c > '9') return "invalid digit found in string";
    return "number too large to fit in target type";
}

fn parseU32(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    const digits = if (s[0] == '+') s[1..] else s;
    if (digits.len == 0) return null;
    for (digits) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

fn limitStr(buf: []u8, s: []const u8, n: usize) []const u8 {
    const count = std.unicode.utf8CountCodepoints(s) catch s.len;
    if (count <= n) return s;
    var it: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
    var i: usize = 0;
    while (i < n) : (i += 1) _ = it.nextCodepointSlice();
    return std.fmt.bufPrint(buf, "{s}...", .{s[0..it.i]}) catch s;
}

fn headerLine(line: []const u8, msg: *Message) error{DecodeFailed}!void {
    // `split_at_first(line, "=")`: none when at 0 or at the very end.
    const p = std.mem.indexOfScalar(u8, line, '=') orelse return;
    if (p == 0 or p >= line.len - 1) return;
    const key = std.mem.trim(u8, line[0..p], ws);
    const val = line[p + 1 ..];
    if (std.mem.eql(u8, key, "FORMAT")) {
        if (!std.mem.eql(u8, std.mem.trim(u8, val, ws), "32-bit_rle_rgbe")) {
            var b: [96]u8 = undefined;
            return util.fail(msg, "The image format `{s}` is not supported", .{limitStr(&b, val, 20)});
        }
    } else if (std.mem.eql(u8, key, "EXPOSURE") or std.mem.eql(u8, key, "PIXASPECT")) {
        const v = std.mem.trim(u8, val, ws);
        if (parseF32(v) == null) return fmtErr(msg, "Cannot parse {s} value as f32: {s}", .{ key, floatErr(v) });
    } else if (std.mem.eql(u8, key, "COLORCORR")) {
        var it = std.mem.tokenizeAny(u8, val, ws);
        for (0..3) |_| {
            const n = it.next() orelse return fmtErr(msg, "Not enough numbers in COLORCORR", .{});
            if (parseF32(n) == null) return fmtErr(msg, "Cannot parse COLORCORR value as f32: {s}", .{floatErr(n)});
        }
        if (it.next() != null) return fmtErr(msg, "Extra numbers in COLORCORR", .{});
    }
}

pub fn decode(data: []const u8, msg: *Message) util.DecodeError!Image {
    var r: util.Reader = .{ .data = data, .msg = msg };
    if (!std.mem.eql(u8, try r.bytes(10), "#?RADIANCE")) return fmtErr(msg, "Radiance HDR signature not found", .{});
    _ = readLine(&r);
    while (true) {
        const line = readLine(&r) orelse return fmtErr(msg, "EOF in header", .{});
        if (line.len == 0) break;
        if (line[0] == '#') continue;
        try headerLine(line, msg);
    }
    const dims = readLine(&r) orelse return fmtErr(msg, "EOF in dimensions line", .{});
    var it = std.mem.tokenizeAny(u8, dims, ws);
    var parts: [4][]const u8 = undefined;
    for (&parts, 0..) |*p, i| p.* = it.next() orelse return fmtErr(msg, "Dimensions line too short: have {d} elements, expected 4", .{i});
    if (it.next() != null) return fmtErr(msg, "Dimensions line too long, expected 4 elements", .{});
    if (!std.mem.eql(u8, parts[0], "-Y") or !std.mem.eql(u8, parts[2], "+X")) {
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        return util.fail(msg, "The decoder for Hdr does not support the format features Orientation {s} {s}", .{ limitStr(&b1, parts[0], 4), limitStr(&b2, parts[2], 4) });
    }
    const height = parseU32(parts[1]) orelse return fmtErr(msg, "Cannot parse height dimension value as u32: {s}", .{intErr(parts[1])});
    const width = parseU32(parts[3]) orelse return fmtErr(msg, "Cannot parse width dimension value as u32: {s}", .{intErr(parts[3])});

    var img = try util.newImage(width, height, .Rgb32F, msg);
    errdefer img.deinit();
    if (width == 0 or height == 0) return img;
    const scan = try util.alloc.alloc([4]u8, width);
    defer util.alloc.free(scan);
    const out = img.samples(f32);
    for (0..height) |y| {
        try readScanline(&r, scan);
        for (scan, 0..) |p, x| {
            const e = p[3];
            const bits: u32 = if (e > 1) @as(u32, e - 1) << 23 else @as(u32, e) << 22;
            const exp = @as(f32, @bitCast(bits)) * 0.00390625;
            const o = out[(y * width + x) * 3 ..][0..3];
            o[0] = exp * @as(f32, @floatFromInt(p[0]));
            o[1] = exp * @as(f32, @floatFromInt(p[1]));
            o[2] = exp * @as(f32, @floatFromInt(p[2]));
        }
    }
    return img;
}

fn readScanline(r: *util.Reader, buf: [][4]u8) error{DecodeFailed}!void {
    const width = buf.len;
    const fb = (try r.bytes(4))[0..4].*;
    if (fb[0] == 2 and fb[1] == 2 and fb[2] < 128) {
        for (0..4) |c| {
            var pos: usize = 0;
            while (pos < width) {
                const rl = try r.byte();
                if (rl <= 128) {
                    if (pos + rl > width) return fmtErr(r.msg, "Wrong length of decoded scanline: got {d}, expected {d}", .{ pos + rl, width });
                    const vals = try r.bytes(rl);
                    for (vals, 0..) |v, i| buf[pos + i][c] = v;
                    pos += rl;
                } else {
                    const n: usize = rl - 128;
                    if (pos + n > width) return fmtErr(r.msg, "Wrong length of decoded scanline: got {d}, expected {d}", .{ pos + n, width });
                    const v = try r.byte();
                    for (0..n) |i| buf[pos + i][c] = v;
                    pos += n;
                }
            }
        }
        return;
    }
    // Old run-length encoding.
    if (fb[0] == 1 and fb[1] == 1 and fb[2] == 1) return fmtErr(r.msg, "First pixel of a scanline shouldn't be run length marker", .{});
    buf[0] = fb;
    var x: usize = 1;
    var mult: usize = 1;
    var prev = fb;
    while (x < width) {
        const p = (try r.bytes(4))[0..4].*;
        if (p[0] == 1 and p[1] == 1 and p[2] == 1) {
            const rl = @as(usize, p[3]) * mult;
            mult *|= 256;
            if (x + rl > width) return fmtErr(r.msg, "Wrong length of decoded scanline: got {d}, expected {d}", .{ x + rl, width });
            @memset(buf[x..][0..rl], prev);
            x += rl;
        } else {
            mult = 1;
            prev = p;
            buf[x] = p;
            x += 1;
        }
    }
}

test "hdr: flat scanline" {
    const data = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 2\n\x80\x40\x20\x81\x80\x40\x20\x81";
    var msg: Message = .{};
    var img = try decode(data, &msg);
    defer img.deinit();
    try std.testing.expectEqual(image.ColorType.Rgb32F, img.color);
    try std.testing.expectEqual(@as(f32, 1.0), img.samples(f32)[0]);
}
