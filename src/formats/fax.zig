//! CCITT Group 4 (T.6) decoding for TIFF compression 4: the `fax` crate
//! (fax34 0.2.7) that the `tiff` crate decodes Group 4 strips and tiles
//! with. Lines come out as 1-bit rows, MSB first, black as 1 and white as 0
//! (whatever the photometric interpretation: the TIFF reader inverts
//! WhiteIsZero afterwards, as it does for uncompressed data).
//!
//! The code tables are looked up the way the crate's generated tables do
//! (a fixed-width peek at the root, then a second peek wide enough for the
//! longest code under that prefix), so that data ending mid-code fails at
//! the same place.

const std = @import("std");

pub const Error = error{ Invalid, Unsupported, OutOfMemory };

// --- bit reader ------------------------------------------------------------------

/// fax34's `ByteReader`: at least 16 bits buffered while input remains.
const BitReader = struct {
    data: []const u8,
    pos: usize = 0,
    partial: u32 = 0,
    valid: u8 = 0,

    fn init(data: []const u8) BitReader {
        var r: BitReader = .{ .data = data };
        r.fill();
        return r;
    }

    fn fill(self: *BitReader) void {
        while (self.valid < 16 and self.pos < self.data.len) {
            self.partial = self.partial << 8 | self.data[self.pos];
            self.pos += 1;
            self.valid += 8;
        }
    }

    fn peek(self: *const BitReader, bits: u8) ?u16 {
        if (bits > 16 or self.valid < bits) return null;
        const mask: u32 = (@as(u32, 1) << @intCast(bits)) - 1;
        return @intCast((self.partial >> @intCast(self.valid - bits)) & mask);
    }

    fn consume(self: *BitReader, bits: u8) void {
        self.valid -|= bits;
        self.fill();
    }
};

// --- code tables -------------------------------------------------------------------

const Code = struct { []const u8, u16 };

const Leaf = struct { value: u16, len: u8 };

/// A root entry: a code of `len` bits (`leaf_bits == 0`), or a second-level
/// table of `1 << leaf_bits` entries at `leaf_start`.
const Root = struct { value: u16 = 0, len: u8 = 0, leaf_bits: u8 = 0, leaf_start: u16 = 0 };

fn Table(comptime root_bits: u8, comptime codes: []const Code) type {
    @setEvalBranchQuota(1_000_000);
    const W = root_bits;
    const matches = struct {
        /// Whether `code` starts with the low `n` bits of `prefix`, read MSB first.
        fn f(code: []const u8, prefix: u32, n: u8) bool {
            if (code.len < n) return false;
            for (0..n) |i| {
                const bit = (prefix >> @intCast(n - 1 - i)) & 1;
                if (code[i] != '0' + @as(u8, @intCast(bit))) return false;
            }
            return true;
        }
    }.f;
    var roots: [1 << W]Root = undefined;
    var leaves: [4096]?Leaf = undefined;
    var n_leaves: usize = 0;
    for (0..1 << W) |p| {
        // A code no longer than the root peek.
        const short: ?Code = for (codes) |c| {
            if (c[0].len <= W and matches(c[0], @intCast(p >> @intCast(W - c[0].len)), @intCast(c[0].len))) break c;
        } else null;
        if (short) |c| {
            roots[p] = .{ .value = c[1], .len = @intCast(c[0].len) };
            continue;
        }
        var count: usize = 0;
        var longest: usize = 0;
        var only: Code = undefined;
        for (codes) |c| if (c[0].len > W and matches(c[0], p, W)) {
            count += 1;
            longest = @max(longest, c[0].len);
            only = c;
        };
        if (count == 0) unreachable;
        if (count == 1) {
            // (A single code under the prefix is taken without checking its tail.)
            roots[p] = .{ .value = only[1], .len = @intCast(only[0].len) };
            continue;
        }
        const m = longest - W;
        roots[p] = .{ .leaf_bits = m, .leaf_start = n_leaves };
        for (0..1 << m) |i| {
            leaves[n_leaves + i] = for (codes) |c| {
                if (c[0].len > W and matches(c[0], p, W) and matches(c[0][W..], @intCast(i >> @intCast(m - (c[0].len - W))), @intCast(c[0].len - W)))
                    break Leaf{ .value = c[1], .len = @intCast(c[0].len - W) };
            } else null;
        }
        n_leaves += 1 << m;
    }
    const final_roots = roots;
    const final_leaves = leaves[0..n_leaves].*;
    return struct {
        const root = final_roots;
        const leaf = final_leaves;

        fn decode(r: *BitReader) ?u16 {
            const e = root[r.peek(W) orelse return null];
            if (leaf.len == 0 or e.leaf_bits == 0) {
                r.consume(e.len);
                return e.value;
            }
            r.consume(W);
            const l = leaf[e.leaf_start + (r.peek(e.leaf_bits) orelse return null)] orelse return null;
            r.consume(l.len);
            return l.value;
        }
    };
}

const Mode = enum(u16) { pass, horizontal, v_m3, v_m2, v_m1, v0, v_p1, v_p2, v_p3, extension, eof };

const mode = Table(7, &.{
    .{ "0001", @backingInt(Mode.pass) },
    .{ "001", @backingInt(Mode.horizontal) },
    .{ "1", @backingInt(Mode.v0) },
    .{ "011", @backingInt(Mode.v_p1) },
    .{ "000011", @backingInt(Mode.v_p2) },
    .{ "0000011", @backingInt(Mode.v_p3) },
    .{ "010", @backingInt(Mode.v_m1) },
    .{ "000010", @backingInt(Mode.v_m2) },
    .{ "0000010", @backingInt(Mode.v_m3) },
    .{ "0000001", @backingInt(Mode.extension) },
    .{ "000000000001", @backingInt(Mode.eof) },
});

// T.4 terminating (0..63) and make-up (64..2560) codes.
const white = Table(4, &.{
    .{ "00110101", 0 },        .{ "000111", 1 },          .{ "0111", 2 },            .{ "1000", 3 },
    .{ "1011", 4 },            .{ "1100", 5 },            .{ "1110", 6 },            .{ "1111", 7 },
    .{ "10011", 8 },           .{ "10100", 9 },           .{ "00111", 10 },          .{ "01000", 11 },
    .{ "001000", 12 },         .{ "000011", 13 },         .{ "110100", 14 },         .{ "110101", 15 },
    .{ "101010", 16 },         .{ "101011", 17 },         .{ "0100111", 18 },        .{ "0001100", 19 },
    .{ "0001000", 20 },        .{ "0010111", 21 },        .{ "0000011", 22 },        .{ "0000100", 23 },
    .{ "0101000", 24 },        .{ "0101011", 25 },        .{ "0010011", 26 },        .{ "0100100", 27 },
    .{ "0011000", 28 },        .{ "00000010", 29 },       .{ "00000011", 30 },       .{ "00011010", 31 },
    .{ "00011011", 32 },       .{ "00010010", 33 },       .{ "00010011", 34 },       .{ "00010100", 35 },
    .{ "00010101", 36 },       .{ "00010110", 37 },       .{ "00010111", 38 },       .{ "00101000", 39 },
    .{ "00101001", 40 },       .{ "00101010", 41 },       .{ "00101011", 42 },       .{ "00101100", 43 },
    .{ "00101101", 44 },       .{ "00000100", 45 },       .{ "00000101", 46 },       .{ "00001010", 47 },
    .{ "00001011", 48 },       .{ "01010010", 49 },       .{ "01010011", 50 },       .{ "01010100", 51 },
    .{ "01010101", 52 },       .{ "00100100", 53 },       .{ "00100101", 54 },       .{ "01011000", 55 },
    .{ "01011001", 56 },       .{ "01011010", 57 },       .{ "01011011", 58 },       .{ "01001010", 59 },
    .{ "01001011", 60 },       .{ "00110010", 61 },       .{ "00110011", 62 },       .{ "00110100", 63 },
    .{ "11011", 64 },          .{ "10010", 128 },         .{ "010111", 192 },        .{ "0110111", 256 },
    .{ "00110110", 320 },      .{ "00110111", 384 },      .{ "01100100", 448 },      .{ "01100101", 512 },
    .{ "01101000", 576 },      .{ "01100111", 640 },      .{ "011001100", 704 },     .{ "011001101", 768 },
    .{ "011010010", 832 },     .{ "011010011", 896 },     .{ "011010100", 960 },     .{ "011010101", 1024 },
    .{ "011010110", 1088 },    .{ "011010111", 1152 },    .{ "011011000", 1216 },    .{ "011011001", 1280 },
    .{ "011011010", 1344 },    .{ "011011011", 1408 },    .{ "010011000", 1472 },    .{ "010011001", 1536 },
    .{ "010011010", 1600 },    .{ "011000", 1664 },       .{ "010011011", 1728 },    .{ "00000001000", 1792 },
    .{ "00000001100", 1856 },  .{ "00000001101", 1920 },  .{ "000000010010", 1984 }, .{ "000000010011", 2048 },
    .{ "000000010100", 2112 }, .{ "000000010101", 2176 }, .{ "000000010110", 2240 }, .{ "000000010111", 2304 },
    .{ "000000011100", 2368 }, .{ "000000011101", 2432 }, .{ "000000011110", 2496 }, .{ "000000011111", 2560 },
});

const black = Table(5, &.{
    .{ "0000110111", 0 },       .{ "010", 1 },              .{ "11", 2 },               .{ "10", 3 },
    .{ "011", 4 },              .{ "0011", 5 },             .{ "0010", 6 },             .{ "00011", 7 },
    .{ "000101", 8 },           .{ "000100", 9 },           .{ "0000100", 10 },         .{ "0000101", 11 },
    .{ "0000111", 12 },         .{ "00000100", 13 },        .{ "00000111", 14 },        .{ "000011000", 15 },
    .{ "0000010111", 16 },      .{ "0000011000", 17 },      .{ "0000001000", 18 },      .{ "00001100111", 19 },
    .{ "00001101000", 20 },     .{ "00001101100", 21 },     .{ "00000110111", 22 },     .{ "00000101000", 23 },
    .{ "00000010111", 24 },     .{ "00000011000", 25 },     .{ "000011001010", 26 },    .{ "000011001011", 27 },
    .{ "000011001100", 28 },    .{ "000011001101", 29 },    .{ "000001101000", 30 },    .{ "000001101001", 31 },
    .{ "000001101010", 32 },    .{ "000001101011", 33 },    .{ "000011010010", 34 },    .{ "000011010011", 35 },
    .{ "000011010100", 36 },    .{ "000011010101", 37 },    .{ "000011010110", 38 },    .{ "000011010111", 39 },
    .{ "000001101100", 40 },    .{ "000001101101", 41 },    .{ "000011011010", 42 },    .{ "000011011011", 43 },
    .{ "000001010100", 44 },    .{ "000001010101", 45 },    .{ "000001010110", 46 },    .{ "000001010111", 47 },
    .{ "000001100100", 48 },    .{ "000001100101", 49 },    .{ "000001010010", 50 },    .{ "000001010011", 51 },
    .{ "000000100100", 52 },    .{ "000000110111", 53 },    .{ "000000111000", 54 },    .{ "000000100111", 55 },
    .{ "000000101000", 56 },    .{ "000001011000", 57 },    .{ "000001011001", 58 },    .{ "000000101011", 59 },
    .{ "000000101100", 60 },    .{ "000001011010", 61 },    .{ "000001100110", 62 },    .{ "000001100111", 63 },
    .{ "0000001111", 64 },      .{ "000011001000", 128 },   .{ "000011001001", 192 },   .{ "000001011011", 256 },
    .{ "000000110011", 320 },   .{ "000000110100", 384 },   .{ "000000110101", 448 },   .{ "0000001101100", 512 },
    .{ "0000001101101", 576 },  .{ "0000001001010", 640 },  .{ "0000001001011", 704 },  .{ "0000001001100", 768 },
    .{ "0000001001101", 832 },  .{ "0000001110010", 896 },  .{ "0000001110011", 960 },  .{ "0000001110100", 1024 },
    .{ "0000001110101", 1088 }, .{ "0000001110110", 1152 }, .{ "0000001110111", 1216 }, .{ "0000001010010", 1280 },
    .{ "0000001010011", 1344 }, .{ "0000001010100", 1408 }, .{ "0000001010101", 1472 }, .{ "0000001011010", 1536 },
    .{ "0000001011011", 1600 }, .{ "0000001100100", 1664 }, .{ "0000001100101", 1728 }, .{ "00000001000", 1792 },
    .{ "00000001100", 1856 },   .{ "00000001101", 1920 },   .{ "000000010010", 1984 },  .{ "000000010011", 2048 },
    .{ "000000010100", 2112 },  .{ "000000010101", 2176 },  .{ "000000010110", 2240 },  .{ "000000010111", 2304 },
    .{ "000000011100", 2368 },  .{ "000000011101", 2432 },  .{ "000000011110", 2496 },  .{ "000000011111", 2560 },
});

/// A run length: make-up codes, then the terminating code (below 64).
fn run(is_white: bool, r: *BitReader) ?u16 {
    var sum: u16 = 0;
    while (true) {
        const n = (if (is_white) white.decode(r) else black.decode(r)) orelse return null;
        sum = std.math.add(u16, sum, n) catch return null;
        if (n < 64) return sum;
    }
}

// --- the reference line --------------------------------------------------------------

/// fax34's `Transitions`: a cursor over the reference line's changing
/// elements (even indices: white to black, odd: black to white).
const Transitions = struct {
    edges: []const u16,
    pos: usize = 0,

    fn seekBack(self: *Transitions, start: u16) void {
        self.pos = @min(self.pos, self.edges.len -| 1);
        while (self.pos > 0 and start < self.edges[self.pos - 1]) self.pos -= 1;
    }

    /// b1: the next change on the reference line past `start` to the given
    /// color (`to_black`: from white to black).
    fn nextColor(self: *Transitions, start: u16, to_black: bool, start_of_row: bool) ?u16 {
        if (start_of_row) {
            const i: usize = if (to_black) 0 else 1;
            self.pos = i + 1;
            return if (i < self.edges.len) self.edges[i] else null;
        }
        while (self.pos < self.edges.len) {
            if (self.edges[self.pos] <= start) {
                self.pos += 1;
                continue;
            }
            if ((self.pos % 2 == 0) != to_black) self.pos += 1;
            break;
        }
        return self.next();
    }

    fn next(self: *Transitions) ?u16 {
        if (self.pos >= self.edges.len) return null;
        defer self.pos += 1;
        return self.edges[self.pos];
    }
};

// --- Group 4 --------------------------------------------------------------------------

pub const Group4 = struct {
    reader: BitReader,
    width: u16,
    /// The last decoded line's changing elements (the next line's reference).
    reference: std.ArrayList(u16) = .empty,
    current: std.ArrayList(u16) = .empty,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator, data: []const u8, width: u16) Group4 {
        return .{ .reader = .init(data), .width = width, .gpa = gpa };
    }

    pub fn deinit(self: *Group4) void {
        self.reference.deinit(self.gpa);
        self.current.deinit(self.gpa);
    }

    /// Decodes the next line into `reference`; false at the end-of-block code.
    pub fn advance(self: *Group4) Error!bool {
        const r = &self.reader;
        const width = self.width;
        var t: Transitions = .{ .edges = self.reference.items };
        var a0: u16 = 0;
        var is_white = true;
        var start_of_row = true;
        while (true) {
            const m: Mode = @fromBackingInt(@intCast(mode.decode(r) orelse return error.Invalid));
            switch (m) {
                .pass => {
                    if (start_of_row and is_white) {
                        t.pos += 1;
                    } else {
                        _ = t.nextColor(a0, is_white, false) orelse return error.Invalid;
                    }
                    if (t.next()) |b2| a0 = b2;
                },
                .v_m3, .v_m2, .v_m1, .v0, .v_p1, .v_p2, .v_p3 => {
                    const delta = @as(i32, @backingInt(m)) - @backingInt(Mode.v0);
                    const b1 = t.nextColor(a0, is_white, start_of_row) orelse width;
                    const a1 = @as(i32, b1) + delta;
                    if (a1 < 0 or a1 > width) break;
                    // (A change at `width` is the end of the line, not stored.)
                    if (a1 < width) try self.current.append(self.gpa, @intCast(a1));
                    is_white = !is_white;
                    a0 = @intCast(a1);
                    if (delta < 0) t.seekBack(a0);
                },
                .horizontal => {
                    const a0a1 = run(is_white, r) orelse return error.Invalid;
                    const a1a2 = run(!is_white, r) orelse return error.Invalid;
                    const a1 = std.math.add(u16, a0, a0a1) catch return error.Invalid;
                    const a2 = std.math.add(u16, a1, a1a2) catch return error.Invalid;
                    if (a1 < width) try self.current.append(self.gpa, a1);
                    if (a2 >= width) break;
                    try self.current.append(self.gpa, a2);
                    a0 = a2;
                },
                .extension => {
                    _ = r.peek(3) orelse return error.Invalid;
                    r.consume(3);
                    return error.Unsupported;
                },
                .eof => return false,
            }
            start_of_row = false;
            if (a0 >= width) break;
        }
        std.mem.swap(std.ArrayList(u16), &self.reference, &self.current);
        self.current.clearRetainingCapacity();
        return true;
    }

    /// The decoded line as `(width + 7) / 8` bytes, MSB first, black = 1
    /// (fax34's `pels`: runs alternate from white, the rest of the line
    /// takes the color after the last change).
    pub fn line(self: *const Group4, out: []u8) void {
        @memset(out, 0);
        const width: usize = self.width;
        var last: u16 = 0;
        var x: usize = 0;
        var is_black = false;
        for (self.reference.items) |p| {
            const n: usize = p -| last;
            last = p;
            if (is_black) setBits(out, x, @min(x + n, width));
            x = @min(x + n, width);
            is_black = !is_black;
        }
        if (is_black) setBits(out, x, width);
    }
};

/// Sets bits [from, to) of an MSB-first row.
fn setBits(row: []u8, from: usize, to: usize) void {
    var i = from;
    while (i < to and i % 8 != 0) : (i += 1) row[i / 8] |= @as(u8, 0x80) >> @intCast(i % 8);
    while (i + 8 <= to) : (i += 8) row[i / 8] = 0xff;
    while (i < to) : (i += 1) row[i / 8] |= @as(u8, 0x80) >> @intCast(i % 8);
}

test "fax: run-length codes" {
    // White 42 is "00101011"; black 42 is "000011011010"; white 1728 + 0.
    var r: BitReader = .init(&.{ 0b0010_1011, 0b0000_1101, 0b1010_0000 });
    try std.testing.expectEqual(@as(?u16, 42), run(true, &r));
    try std.testing.expectEqual(@as(?u16, 42), run(false, &r));
    // make-up 1728 (010011011) + terminating 0 (00110101)
    var r2: BitReader = .init(&.{ 0b0100_1101, 0b1001_1010, 0b1000_0000, 0 });
    try std.testing.expectEqual(@as(?u16, 1728), run(true, &r2));
}

test "fax: group 4 lines" {
    const gpa = std.testing.allocator;
    // Width 16. Line 1: horizontal (001) white 3 (1000) black 2 (11), then
    // V0 (1) against the empty reference: b1 = width, ends the line.
    // Line 2: V0, V0, V0: the same changes as line 1. Then EOFB.
    // Bits: 001 1000 11 1 | 1 1 1 | 000000000001 000000000001
    const bits = "0011000111" ++ "111" ++ "000000000001" ++ "000000000001";
    var data: [8]u8 = @splat(0);
    for (bits, 0..) |c, i| {
        if (c == '1') data[i / 8] |= @as(u8, 0x80) >> @intCast(i % 8);
    }
    var g: Group4 = .init(gpa, &data, 16);
    defer g.deinit();
    var row: [2]u8 = undefined;
    try std.testing.expect(try g.advance());
    g.line(&row);
    try std.testing.expectEqualSlices(u8, &.{ 0b0001_1000, 0 }, &row);
    try std.testing.expect(try g.advance());
    g.line(&row);
    try std.testing.expectEqualSlices(u8, &.{ 0b0001_1000, 0 }, &row);
    try std.testing.expect(!try g.advance());
}
