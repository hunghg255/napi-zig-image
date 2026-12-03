//! A port of svgtypes 0.16's `Color::from_str` (CSS colors: `#rgb[a]`,
//! `#rrggbb[aa]`, `rgb[a]()`, `hsl[a]()`, `hwb()`, the named colors and
//! `transparent`), which upstream uses to parse `fromSvg`'s background,
//! with the same results and the same error messages.

const std = @import("std");

pub const Color = struct { r: u8, g: u8, b: u8, a: u8 };

/// svgtypes' `Error` (its `Display` text is what upstream throws).
pub const Error = union(enum) {
    unexpected_end_of_stream,
    unexpected_data: usize,
    invalid_value,
    /// The byte found, the byte expected, and the position.
    invalid_char: struct { found: u8, expected: u8, pos: usize },
    invalid_number: usize,

    pub fn format(self: Error, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .unexpected_end_of_stream => try w.writeAll("unexpected end of stream"),
            .unexpected_data => |p| try w.print("unexpected data at position {d}", .{p}),
            .invalid_value => try w.writeAll("invalid value"),
            // Rust prints the found byte `as char`: a byte >= 0x80 is the
            // code point of the same value (Latin-1), UTF-8 encoded.
            .invalid_char => |c| {
                try w.print("expected '{c}' not '", .{c.expected});
                if (c.found < 0x80) try w.writeByte(c.found) else {
                    try w.writeByte(0xc0 | (c.found >> 6));
                    try w.writeByte(0x80 | (c.found & 0x3f));
                }
                try w.print("' at position {d}", .{c.pos});
            },
            .invalid_number => |p| try w.print("invalid number at position {d}", .{p}),
        }
    }
};

pub const Result = union(enum) { ok: Color, err: Error };

/// `text.parse::<svgtypes::Color>()`.
pub fn parse(text: []const u8) Result {
    var s: Stream = .{ .text = text };
    const c = s.parseColor() catch return .{ .err = s.err };
    s.skipSpaces();
    if (!s.atEnd()) return .{ .err = .{ .unexpected_data = s.charPos(s.pos) } };
    return .{ .ok = c };
}

const Fail = error{Parse};

const Stream = struct {
    text: []const u8,
    pos: usize = 0,
    err: Error = .invalid_value,

    fn fail(self: *Stream, e: Error) Fail {
        self.err = e;
        return error.Parse;
    }

    fn atEnd(self: *const Stream) bool {
        return self.pos >= self.text.len;
    }

    fn curr(self: *Stream) Fail!u8 {
        if (self.atEnd()) return self.fail(.unexpected_end_of_stream);
        return self.text[self.pos];
    }

    fn isCurr(self: *const Stream, c: u8) bool {
        return !self.atEnd() and self.text[self.pos] == c;
    }

    fn startsWith(self: *const Stream, prefix: []const u8) bool {
        return std.mem.startsWith(u8, self.text[@min(self.pos, self.text.len)..], prefix);
    }

    /// `calc_char_pos_at`: 1 + the number of characters before `byte_pos`.
    fn charPos(self: *const Stream, byte_pos: usize) usize {
        var pos: usize = 1;
        for (self.text[0..@min(byte_pos, self.text.len)]) |b| {
            if (b & 0xc0 != 0x80) pos += 1;
        }
        return pos;
    }

    fn skipSpaces(self: *Stream) void {
        while (!self.atEnd() and isSpace(self.text[self.pos])) self.pos += 1;
    }

    fn skipDigits(self: *Stream) void {
        while (!self.atEnd() and std.ascii.isDigit(self.text[self.pos])) self.pos += 1;
    }

    fn consumeByte(self: *Stream, c: u8) Fail!void {
        const b = try self.curr();
        if (b != c) return self.fail(.{ .invalid_char = .{ .found = b, .expected = c, .pos = self.charPos(self.pos) } });
        self.pos += 1;
    }

    fn listSeparator(self: *Stream) void {
        if (self.isCurr(',')) self.pos += 1;
    }

    fn parseNumber(self: *Stream) Fail!f64 {
        self.skipSpaces();
        const start = self.pos;
        if (self.atEnd()) return self.fail(.{ .invalid_number = self.charPos(start) });
        return self.numberImpl() orelse self.fail(.{ .invalid_number = self.charPos(start) });
    }

    fn numberImpl(self: *Stream) ?f64 {
        const start = self.pos;
        var c = self.text[self.pos];
        if (c == '+' or c == '-') {
            self.pos += 1;
            if (self.atEnd()) return null;
            c = self.text[self.pos];
        }
        switch (c) {
            '0'...'9' => self.skipDigits(),
            '.' => {},
            else => return null,
        }
        if (self.isCurr('.')) {
            self.pos += 1;
            self.skipDigits();
        }
        if (self.isCurr('e') or self.isCurr('E')) {
            if (self.pos + 1 >= self.text.len) return null;
            const c2 = self.text[self.pos + 1];
            if (c2 != 'm' and c2 != 'x') {
                self.pos += 1;
                switch (self.text[self.pos]) {
                    '+', '-' => {
                        self.pos += 1;
                        self.skipDigits();
                    },
                    '0'...'9' => self.skipDigits(),
                    else => return null,
                }
            }
        }
        const n = parseRustFloat(self.text[start..self.pos]) orelse return null;
        return if (std.math.isFinite(n)) n else null;
    }

    fn listNumber(self: *Stream) Fail!f64 {
        if (self.atEnd()) return self.fail(.unexpected_end_of_stream);
        const n = try self.parseNumber();
        self.skipSpaces();
        self.listSeparator();
        return n;
    }

    fn numberOrPercent(self: *Stream) Fail!f64 {
        self.skipSpaces();
        const n = try self.parseNumber();
        if (self.startsWith("%")) {
            self.pos += 1;
            return n / 100.0;
        }
        return n;
    }

    fn listNumberOrPercent(self: *Stream) Fail!f64 {
        if (self.atEnd()) return self.fail(.unexpected_end_of_stream);
        const n = try self.numberOrPercent();
        self.skipSpaces();
        self.listSeparator();
        return n;
    }

    /// An angle, in degrees.
    fn parseAngle(self: *Stream) Fail!f64 {
        self.skipSpaces();
        const n = try self.parseNumber();
        if (self.atEnd()) return n;
        if (self.startsWith("deg")) {
            self.pos += 3;
        } else if (self.startsWith("grad")) {
            self.pos += 4;
            return n * 180.0 / 200.0;
        } else if (self.startsWith("rad")) {
            self.pos += 3;
            return n * (180.0 / std.math.pi);
        } else if (self.startsWith("turn")) {
            self.pos += 4;
            return n * 360.0;
        }
        return n;
    }

    fn listAngle(self: *Stream) Fail!f64 {
        if (self.atEnd()) return self.fail(.unexpected_end_of_stream);
        const a = try self.parseAngle();
        self.skipSpaces();
        self.listSeparator();
        return a;
    }

    fn parseColor(self: *Stream) Fail!Color {
        self.skipSpaces();
        var color: Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
        if (try self.curr() == '#') {
            self.pos += 1;
            const start = self.pos;
            while (!self.atEnd() and std.ascii.isHex(self.text[self.pos])) self.pos += 1;
            const h = self.text[start..self.pos];
            switch (h.len) {
                6, 8 => {
                    color.r = hexPair(h[0], h[1]);
                    color.g = hexPair(h[2], h[3]);
                    color.b = hexPair(h[4], h[5]);
                    if (h.len == 8) color.a = hexPair(h[6], h[7]);
                },
                3, 4 => {
                    color.r = hexPair(h[0], h[0]);
                    color.g = hexPair(h[1], h[1]);
                    color.b = hexPair(h[2], h[2]);
                    if (h.len == 4) color.a = hexPair(h[3], h[3]);
                },
                else => return self.fail(.invalid_value),
            }
            return color;
        }
        const start = self.pos;
        while (!self.atEnd() and isAsciiIdent(self.text[self.pos])) self.pos += 1;
        var name_buf: [32]u8 = undefined;
        const raw = self.text[start..self.pos];
        if (raw.len > name_buf.len) return self.fail(.invalid_value);
        const name = std.ascii.lowerString(&name_buf, raw);
        if (eql(name, "rgb") or eql(name, "rgba")) {
            try self.consumeByte('(');
            const value = try self.parseNumber();
            var is_percent = false;
            if (self.startsWith("%")) {
                self.pos += 1;
                is_percent = true;
            }
            self.skipSpaces();
            self.listSeparator();
            if (is_percent) {
                color.r = sat((value / 100.0) * 255.0);
                color.g = sat(try self.listNumberOrPercent() * 255.0);
                color.b = sat(try self.listNumberOrPercent() * 255.0);
            } else {
                color.r = sat(value);
                color.g = sat(try self.listNumber());
                color.b = sat(try self.listNumber());
            }
            self.skipSpaces();
            if (!self.startsWith(")")) {
                if (self.isCurr('/')) {
                    self.pos += 1;
                    self.skipSpaces();
                }
                color.a = sat(try self.listNumber() * 255.0);
            }
            self.skipSpaces();
            try self.consumeByte(')');
        } else if (eql(name, "hsl") or eql(name, "hsla")) {
            try self.consumeByte('(');
            var hue = try self.listAngle();
            hue = @rem(@rem(hue, 360.0) + 360.0, 360.0);
            const saturation = std.math.clamp(try self.listNumberOrPercent(), 0.0, 1.0);
            const lightness = std.math.clamp(try self.listNumberOrPercent(), 0.0, 1.0);
            color = hslToRgb(@as(f32, @floatCast(hue)) / 60.0, @floatCast(saturation), @floatCast(lightness));
            self.skipSpaces();
            if (!self.startsWith(")")) {
                if (self.isCurr('/')) {
                    self.pos += 1;
                    self.skipSpaces();
                }
                color.a = sat(try self.listNumberOrPercent() * 255.0);
            }
            self.skipSpaces();
            try self.consumeByte(')');
        } else if (eql(name, "hwb")) {
            try self.consumeByte('(');
            var hue = try self.parseAngle();
            hue = @rem(@rem(hue, 360.0) + 360.0, 360.0);
            const white = std.math.clamp(try self.hwbComponent(), 0.0, 1.0);
            const black = std.math.clamp(try self.hwbComponent(), 0.0, 1.0);
            color = hwbToRgb(@as(f32, @floatCast(hue)) / 60.0, @floatCast(white), @floatCast(black));
            self.skipSpaces();
            if (self.isCurr('/')) {
                self.pos += 1;
                color.a = sat(try self.numberOrPercent() * 255.0);
            }
            self.skipSpaces();
            try self.consumeByte(')');
        } else {
            for (named_colors) |entry| {
                if (eql(entry[0], name)) {
                    const v = entry[1];
                    return .{ .r = v[0], .g = v[1], .b = v[2], .a = v[3] };
                }
            }
            return self.fail(.invalid_value);
        }
        return color;
    }

    fn hwbComponent(self: *Stream) Fail!f64 {
        const n = try self.parseNumber();
        if (self.startsWith("%")) self.pos += 1;
        return n / 100.0;
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn isAsciiIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

fn hexPair(a: u8, b: u8) u8 {
    return (std.fmt.charToDigit(a, 16) catch 0) << 4 | (std.fmt.charToDigit(b, 16) catch 0);
}

/// Rust's `x.round() as u8`: rounds half away from zero, saturates, NaN is 0.
fn sat(x: anytype) u8 {
    if (std.math.isNan(x)) return 0;
    const r = @round(x);
    if (r <= 0) return 0;
    if (r >= 255) return 255;
    return @intFromFloat(r);
}

/// Rust's `f64::from_str` on the digits the stream accepted: a sign,
/// digits, an optional fraction and exponent. ("." alone is an error.)
fn parseRustFloat(s: []const u8) ?f64 {
    var digits: usize = 0;
    for (s) |c| {
        if (c == 'e' or c == 'E') break;
        if (std.ascii.isDigit(c)) digits += 1;
    }
    if (digits == 0) return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

fn hslToRgbF32(hue: f32, saturation: f32, lightness: f32) [3]f32 {
    const t2 = if (lightness <= 0.5) lightness * (saturation + 1.0) else lightness + saturation - (lightness * saturation);
    const t1 = lightness * 2.0 - t2;
    return .{ hueToRgb(t1, t2, hue + 2.0), hueToRgb(t1, t2, hue), hueToRgb(t1, t2, hue - 2.0) };
}

fn hueToRgb(t1: f32, t2: f32, hue_in: f32) f32 {
    var hue = hue_in;
    if (hue < 0.0) hue += 6.0;
    if (hue >= 6.0) hue -= 6.0;
    if (hue < 1.0) return (t2 - t1) * hue + t1;
    if (hue < 3.0) return t2;
    if (hue < 4.0) return (t2 - t1) * (4.0 - hue) + t1;
    return t1;
}

fn rgbF32(c: [3]f32) Color {
    return .{ .r = sat(c[0] * 255.0), .g = sat(c[1] * 255.0), .b = sat(c[2] * 255.0), .a = 255 };
}

fn hslToRgb(hue: f32, saturation: f32, lightness: f32) Color {
    return rgbF32(hslToRgbF32(hue, saturation, lightness));
}

fn hwbToRgb(hue: f32, white: f32, black: f32) Color {
    if (white + black >= 1.0) {
        const gray = white / (white + black);
        return rgbF32(.{ gray, gray, gray });
    }
    const factor = 1.0 - white - black;
    var c = hslToRgbF32(hue, 1.0, 0.5);
    for (&c) |*v| v.* = v.* * factor + white;
    return rgbF32(c);
}

const named_colors = [_]struct { []const u8, [4]u8 }{
    .{ "aliceblue", .{ 240, 248, 255, 255 } },
    .{ "antiquewhite", .{ 250, 235, 215, 255 } },
    .{ "aqua", .{ 0, 255, 255, 255 } },
    .{ "aquamarine", .{ 127, 255, 212, 255 } },
    .{ "azure", .{ 240, 255, 255, 255 } },
    .{ "beige", .{ 245, 245, 220, 255 } },
    .{ "bisque", .{ 255, 228, 196, 255 } },
    .{ "black", .{ 0, 0, 0, 255 } },
    .{ "blanchedalmond", .{ 255, 235, 205, 255 } },
    .{ "blue", .{ 0, 0, 255, 255 } },
    .{ "blueviolet", .{ 138, 43, 226, 255 } },
    .{ "brown", .{ 165, 42, 42, 255 } },
    .{ "burlywood", .{ 222, 184, 135, 255 } },
    .{ "cadetblue", .{ 95, 158, 160, 255 } },
    .{ "chartreuse", .{ 127, 255, 0, 255 } },
    .{ "chocolate", .{ 210, 105, 30, 255 } },
    .{ "coral", .{ 255, 127, 80, 255 } },
    .{ "cornflowerblue", .{ 100, 149, 237, 255 } },
    .{ "cornsilk", .{ 255, 248, 220, 255 } },
    .{ "crimson", .{ 220, 20, 60, 255 } },
    .{ "cyan", .{ 0, 255, 255, 255 } },
    .{ "darkblue", .{ 0, 0, 139, 255 } },
    .{ "darkcyan", .{ 0, 139, 139, 255 } },
    .{ "darkgoldenrod", .{ 184, 134, 11, 255 } },
    .{ "darkgray", .{ 169, 169, 169, 255 } },
    .{ "darkgreen", .{ 0, 100, 0, 255 } },
    .{ "darkgrey", .{ 169, 169, 169, 255 } },
    .{ "darkkhaki", .{ 189, 183, 107, 255 } },
    .{ "darkmagenta", .{ 139, 0, 139, 255 } },
    .{ "darkolivegreen", .{ 85, 107, 47, 255 } },
    .{ "darkorange", .{ 255, 140, 0, 255 } },
    .{ "darkorchid", .{ 153, 50, 204, 255 } },
    .{ "darkred", .{ 139, 0, 0, 255 } },
    .{ "darksalmon", .{ 233, 150, 122, 255 } },
    .{ "darkseagreen", .{ 143, 188, 143, 255 } },
    .{ "darkslateblue", .{ 72, 61, 139, 255 } },
    .{ "darkslategray", .{ 47, 79, 79, 255 } },
    .{ "darkslategrey", .{ 47, 79, 79, 255 } },
    .{ "darkturquoise", .{ 0, 206, 209, 255 } },
    .{ "darkviolet", .{ 148, 0, 211, 255 } },
    .{ "deeppink", .{ 255, 20, 147, 255 } },
    .{ "deepskyblue", .{ 0, 191, 255, 255 } },
    .{ "dimgray", .{ 105, 105, 105, 255 } },
    .{ "dimgrey", .{ 105, 105, 105, 255 } },
    .{ "dodgerblue", .{ 30, 144, 255, 255 } },
    .{ "firebrick", .{ 178, 34, 34, 255 } },
    .{ "floralwhite", .{ 255, 250, 240, 255 } },
    .{ "forestgreen", .{ 34, 139, 34, 255 } },
    .{ "fuchsia", .{ 255, 0, 255, 255 } },
    .{ "gainsboro", .{ 220, 220, 220, 255 } },
    .{ "ghostwhite", .{ 248, 248, 255, 255 } },
    .{ "gold", .{ 255, 215, 0, 255 } },
    .{ "goldenrod", .{ 218, 165, 32, 255 } },
    .{ "gray", .{ 128, 128, 128, 255 } },
    .{ "green", .{ 0, 128, 0, 255 } },
    .{ "greenyellow", .{ 173, 255, 47, 255 } },
    .{ "grey", .{ 128, 128, 128, 255 } },
    .{ "honeydew", .{ 240, 255, 240, 255 } },
    .{ "hotpink", .{ 255, 105, 180, 255 } },
    .{ "indianred", .{ 205, 92, 92, 255 } },
    .{ "indigo", .{ 75, 0, 130, 255 } },
    .{ "ivory", .{ 255, 255, 240, 255 } },
    .{ "khaki", .{ 240, 230, 140, 255 } },
    .{ "lavender", .{ 230, 230, 250, 255 } },
    .{ "lavenderblush", .{ 255, 240, 245, 255 } },
    .{ "lawngreen", .{ 124, 252, 0, 255 } },
    .{ "lemonchiffon", .{ 255, 250, 205, 255 } },
    .{ "lightblue", .{ 173, 216, 230, 255 } },
    .{ "lightcoral", .{ 240, 128, 128, 255 } },
    .{ "lightcyan", .{ 224, 255, 255, 255 } },
    .{ "lightgoldenrodyellow", .{ 250, 250, 210, 255 } },
    .{ "lightgray", .{ 211, 211, 211, 255 } },
    .{ "lightgreen", .{ 144, 238, 144, 255 } },
    .{ "lightgrey", .{ 211, 211, 211, 255 } },
    .{ "lightpink", .{ 255, 182, 193, 255 } },
    .{ "lightsalmon", .{ 255, 160, 122, 255 } },
    .{ "lightseagreen", .{ 32, 178, 170, 255 } },
    .{ "lightskyblue", .{ 135, 206, 250, 255 } },
    .{ "lightslategray", .{ 119, 136, 153, 255 } },
    .{ "lightslategrey", .{ 119, 136, 153, 255 } },
    .{ "lightsteelblue", .{ 176, 196, 222, 255 } },
    .{ "lightyellow", .{ 255, 255, 224, 255 } },
    .{ "lime", .{ 0, 255, 0, 255 } },
    .{ "limegreen", .{ 50, 205, 50, 255 } },
    .{ "linen", .{ 250, 240, 230, 255 } },
    .{ "magenta", .{ 255, 0, 255, 255 } },
    .{ "maroon", .{ 128, 0, 0, 255 } },
    .{ "mediumaquamarine", .{ 102, 205, 170, 255 } },
    .{ "mediumblue", .{ 0, 0, 205, 255 } },
    .{ "mediumorchid", .{ 186, 85, 211, 255 } },
    .{ "mediumpurple", .{ 147, 112, 219, 255 } },
    .{ "mediumseagreen", .{ 60, 179, 113, 255 } },
    .{ "mediumslateblue", .{ 123, 104, 238, 255 } },
    .{ "mediumspringgreen", .{ 0, 250, 154, 255 } },
    .{ "mediumturquoise", .{ 72, 209, 204, 255 } },
    .{ "mediumvioletred", .{ 199, 21, 133, 255 } },
    .{ "midnightblue", .{ 25, 25, 112, 255 } },
    .{ "mintcream", .{ 245, 255, 250, 255 } },
    .{ "mistyrose", .{ 255, 228, 225, 255 } },
    .{ "moccasin", .{ 255, 228, 181, 255 } },
    .{ "navajowhite", .{ 255, 222, 173, 255 } },
    .{ "navy", .{ 0, 0, 128, 255 } },
    .{ "oldlace", .{ 253, 245, 230, 255 } },
    .{ "olive", .{ 128, 128, 0, 255 } },
    .{ "olivedrab", .{ 107, 142, 35, 255 } },
    .{ "orange", .{ 255, 165, 0, 255 } },
    .{ "orangered", .{ 255, 69, 0, 255 } },
    .{ "orchid", .{ 218, 112, 214, 255 } },
    .{ "palegoldenrod", .{ 238, 232, 170, 255 } },
    .{ "palegreen", .{ 152, 251, 152, 255 } },
    .{ "paleturquoise", .{ 175, 238, 238, 255 } },
    .{ "palevioletred", .{ 219, 112, 147, 255 } },
    .{ "papayawhip", .{ 255, 239, 213, 255 } },
    .{ "peachpuff", .{ 255, 218, 185, 255 } },
    .{ "peru", .{ 205, 133, 63, 255 } },
    .{ "pink", .{ 255, 192, 203, 255 } },
    .{ "plum", .{ 221, 160, 221, 255 } },
    .{ "powderblue", .{ 176, 224, 230, 255 } },
    .{ "purple", .{ 128, 0, 128, 255 } },
    .{ "red", .{ 255, 0, 0, 255 } },
    .{ "rosybrown", .{ 188, 143, 143, 255 } },
    .{ "royalblue", .{ 65, 105, 225, 255 } },
    .{ "saddlebrown", .{ 139, 69, 19, 255 } },
    .{ "salmon", .{ 250, 128, 114, 255 } },
    .{ "sandybrown", .{ 244, 164, 96, 255 } },
    .{ "seagreen", .{ 46, 139, 87, 255 } },
    .{ "seashell", .{ 255, 245, 238, 255 } },
    .{ "sienna", .{ 160, 82, 45, 255 } },
    .{ "silver", .{ 192, 192, 192, 255 } },
    .{ "skyblue", .{ 135, 206, 235, 255 } },
    .{ "slateblue", .{ 106, 90, 205, 255 } },
    .{ "slategray", .{ 112, 128, 144, 255 } },
    .{ "slategrey", .{ 112, 128, 144, 255 } },
    .{ "snow", .{ 255, 250, 250, 255 } },
    .{ "springgreen", .{ 0, 255, 127, 255 } },
    .{ "steelblue", .{ 70, 130, 180, 255 } },
    .{ "tan", .{ 210, 180, 140, 255 } },
    .{ "teal", .{ 0, 128, 128, 255 } },
    .{ "thistle", .{ 216, 191, 216, 255 } },
    .{ "tomato", .{ 255, 99, 71, 255 } },
    .{ "transparent", .{ 0, 0, 0, 0 } },
    .{ "turquoise", .{ 64, 224, 208, 255 } },
    .{ "violet", .{ 238, 130, 238, 255 } },
    .{ "wheat", .{ 245, 222, 179, 255 } },
    .{ "white", .{ 255, 255, 255, 255 } },
    .{ "whitesmoke", .{ 245, 245, 245, 255 } },
    .{ "yellow", .{ 255, 255, 0, 255 } },
    .{ "yellowgreen", .{ 154, 205, 50, 255 } },
};

fn expectColor(text: []const u8, r: u8, g: u8, b: u8, a: u8) !void {
    const res = parse(text);
    try std.testing.expectEqual(Result{ .ok = .{ .r = r, .g = g, .b = b, .a = a } }, res);
}

fn expectError(text: []const u8, message: []const u8) !void {
    const res = parse(text);
    var buf: [128]u8 = undefined;
    const got = try std.fmt.bufPrint(&buf, "{f}", .{res.err});
    try std.testing.expectEqualStrings(message, got);
}

// Expected values: svgtypes 0.16.2 itself (a Rust program run on each string).
test "svgtypes colors" {
    try expectColor("#ff0000", 255, 0, 0, 255);
    try expectColor("#f00", 255, 0, 0, 255);
    try expectColor("#ff000080", 255, 0, 0, 128);
    try expectColor("#f008", 255, 0, 0, 136);
    try expectColor("rgb(254, 203, 231)", 254, 203, 231, 255);
    try expectColor("rgb(77%, 17%, 0%)", 196, 43, 0, 255);
    try expectColor("rgb(10%, 20%, 30%)", 26, 51, 77, 255);
    try expectColor("rgb(-50, 40, 300)", 0, 40, 255, 255);
    try expectColor("rgb(1e2, 1e1, 0)", 100, 10, 0, 255);
    try expectError(" rgb ( 1 , 2 , 3 ) ", "expected '(' not ' ' at position 5");
    try expectColor("rgba(10, 20, 30, 0.5)", 10, 20, 30, 128);
    try expectColor("rgba(10, 20, 30, .8)", 10, 20, 30, 204);
    try expectColor("rgb(10 20 30 / 0.5)", 10, 20, 30, 128);
    try expectColor("RGB(254, 203, 231)", 254, 203, 231, 255);
    try expectColor("hsl(120, 100%, 75%)", 128, 255, 128, 255);
    try expectColor("hsla(120, 100%, 75%, 0.5)", 128, 255, 128, 128);
    try expectColor("hsl(120deg, 100%, 75%)", 128, 255, 128, 255);
    try expectColor("hsl(-120, 100%, 75%)", 128, 128, 255, 255);
    try expectColor("hwb(0 0% 0%)", 255, 0, 0, 255);
    try expectColor("hwb(0 50% 50%)", 128, 128, 128, 255);
    try expectColor("hwb(120 20% 30% / 0.5)", 51, 179, 51, 128);
    try expectColor("red", 255, 0, 0, 255);
    try expectColor("RED", 255, 0, 0, 255);
    try expectColor("transparent", 0, 0, 0, 0);
    try expectColor("  lightgoldenrodyellow ", 250, 250, 210, 255);
    try expectColor("#ff00", 255, 255, 0, 0);
    try expectError("", "unexpected end of stream");
    try expectError("text", "invalid value");
    try expectError("#ff0000 x", "unexpected data at position 9");
    try expectError("rgb(1,2)", "invalid number at position 8");
    try expectError("rgb 1,2,3)", "expected '(' not ' ' at position 4");
    try expectError("rgb(1,2,3", "unexpected end of stream");
    try expectError("rgb(q)", "invalid number at position 5");
    try expectError("rgb(é)", "invalid number at position 5");
    try expectError("rgbé(1,2,3)", "expected '(' not 'Ã' at position 4");
    try expectError("rgb(1,2,3)é", "unexpected data at position 11");
    try expectColor("hsl(1rad, 50%, 50%)", 191, 186, 64, 255);
    try expectColor("hsl(1turn, 50%, 50%)", 191, 64, 64, 255);
    try expectColor("hsl(100grad, 50%, 50%)", 128, 191, 64, 255);
    try expectColor("hsl(0.5, 0.5, 0.5)", 191, 65, 64, 255);
    try expectError("rgba(0,0,0,50%)", "expected ')' not '%' at position 14");
    try expectColor("rgb(1.5, 2.5, 3.5)", 2, 3, 4, 255);
    try expectColor("rgb(.5e1, 1e-1, 1E+1)", 5, 0, 10, 255);
    try expectError("rgb(1e, 2, 3)", "invalid number at position 5");
    try expectError("rgb(1em, 2, 3)", "invalid number at position 6");
    try expectColor("rgb(+5, -0, 0)", 5, 0, 0, 255);
    try expectError("currentColor", "invalid value");
    try expectError("inherit", "invalid value");
    try expectError("#GGG", "invalid value");
    try expectError("#12345", "invalid value");
    try expectColor("rgb(10%, 20, 30)", 26, 255, 255, 255);
    try expectError("rgb(10, 20%, 30)", "invalid number at position 11");
    try expectColor("hwb(0 0 0)", 255, 0, 0, 255);
    try expectError("hwb(30, 10%, 10%)", "invalid number at position 7");
    try expectColor("hsl(30 10% 10% / 50%)", 28, 26, 23, 128);
    try expectColor("rgb(255,255,255,2)", 255, 255, 255, 255);
    try expectColor("rgb(1,2,3,)", 1, 2, 3, 255);
    try expectError("hsl(a)", "invalid number at position 5");
    try expectColor("rgb(1,2,3)  ", 1, 2, 3, 255);
    try expectColor("white", 255, 255, 255, 255);
}
