//! A port of fdeflate 0.3's `Compressor` and `StoredOnlyCompressor`, the
//! zlib streams of the png crate's (0.18) `Compression::Fast`, which
//! upstream's PNG encoder uses for `CompressionType.Fast` and for the PNG
//! inside an ICO. The output is byte-identical to fdeflate's: one dynamic
//! block with fixed, PNG-tuned Huffman codes, where the only matches are
//! runs of zeros (distance 1). It is also much faster than libdeflate's
//! level 1.

const std = @import("std");
const codecs = @import("codecs.zig");

const lengths: [286]u8 = .{
    2,  3,  4,  5,  5,  6,  6,  7,  7,  7,  8,  8,  8,  8,  8,  9,  9,  9,  9,  9,  9,  9,  10, 10, 10, 10, 10, 10, 10,
    10, 10, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 11, 11, 11, 11, 11, 11, 11,
    11, 11, 11, 10, 11, 10, 10, 10, 10, 10, 10, 10, 10, 10, 9,  9,  9,  9,  9,  8,  9,  8,  8,  8,  8,  8,  7,
    7,  7,  6,  6,  6,  5,  4,  3,  12, 12, 12, 9,  9,  11, 10, 11, 11, 10, 11, 11, 11, 11, 11, 11, 12, 11,
    12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 12, 9,
};

/// Canonical codes for `lengths`, bit-reversed (deflate writes them from
/// the least significant bit).
const codes: [286]u16 = blk: {
    @setEvalBranchQuota(100_000);
    var c: [286]u16 = @splat(0);
    var code: u32 = 0;
    for (1..17) |len| {
        for (lengths, 0..) |l, i| if (l == len) {
            c[i] = @bitReverse(@as(u16, @intCast(code))) >> @intCast(16 - len);
            code += 1;
        };
        code <<= 1;
    }
    if (code != 2 << 16) @compileError("invalid code lengths");
    break :blk c;
};

/// The length symbol and its number of extra bits, for lengths 3..258.
const length_symbol: [256]u16 = lengthTables()[0];
const length_extra: [256]u8 = lengthTables()[1];

fn lengthTables() struct { [256]u16, [256]u8 } {
    const base = [29]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
    const extra = [29]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
    var sym: [256]u16 = undefined;
    var ext: [256]u8 = undefined;
    @setEvalBranchQuota(10000);
    for (0..256) |i| {
        const len = i + 3;
        var k: usize = 28;
        while (base[k] > len) k -= 1;
        sym[i] = @intCast(257 + k);
        ext[i] = extra[k];
    }
    return .{ sym, ext };
}

/// fdeflate's 54-byte header: the zlib header and the dynamic block's
/// code length tables (the last byte holds 5 bits).
const header = [54]u8{
    120, 1,   237, 192, 3,   160, 36,  89,  150, 198, 241, 255, 119, 238, 141, 200, 204, 167,
    114, 75,  99,  174, 109, 219, 182, 109, 219, 182, 109, 219, 182, 109, 105, 140, 158, 150,
    74,  175, 158, 50,  51,  34,  238, 249, 118, 183, 106, 122, 166, 135, 59,  107, 213, 15,
};

/// The most bytes `Compressor` writes for `n` input bytes, in `rows`
/// calls of `writeData` (a literal is at most 12 bits; a call can end on
/// a run, at most 2 + 10 bits, plus 8 bytes of bit buffer slack).
pub fn bound(n: usize, rows: usize) usize {
    return header.len + n + n / 2 + 2 * rows + 32;
}

pub const Compressor = struct {
    out: [*]u8,
    pos: usize = 0,
    buffer: u64 = 0,
    nbits: u8 = 0,
    adler: u32 = 1,

    /// `out` must hold `bound(...)` bytes.
    pub fn init(out: []u8) Compressor {
        var c: Compressor = .{ .out = out.ptr };
        @memcpy(out[0..53], header[0..53]);
        c.pos = 53;
        c.writeBits(header[53], 5);
        return c;
    }

    inline fn writeBits(c: *Compressor, bits: u64, nbits: u8) void {
        c.buffer |= bits << @intCast(c.nbits);
        c.nbits += nbits;
        if (c.nbits >= 64) {
            std.mem.writeInt(u64, c.out[c.pos..][0..8], c.buffer, .little);
            c.pos += 8;
            c.nbits -= 64;
            const shift = nbits - c.nbits;
            c.buffer = if (shift >= 64) 0 else bits >> @intCast(shift);
        }
    }

    inline fn literal(c: *Compressor, b: u8) void {
        c.writeBits(codes[b], lengths[b]);
    }

    fn writeRun(c: *Compressor, run_: u32) void {
        var run = run_;
        c.writeBits(codes[0], lengths[0]);
        run -= 1;
        while (run >= 258) {
            c.writeBits(codes[285], lengths[285] + 1);
            run -= 258;
        }
        if (run > 4) {
            const sym = length_symbol[run - 3];
            c.writeBits(codes[sym], lengths[sym]);
            const len_extra = length_extra[run - 3];
            const mask = (@as(u32, 1) << @intCast(len_extra)) - 1;
            c.writeBits((run - 3) & mask, len_extra + 1);
        } else {
            c.writeBits(0, @intCast(run * lengths[0]));
        }
    }

    pub fn writeData(c: *Compressor, data: []const u8) void {
        c.adler = codecs.deflate.libdeflate_adler32(c.adler, data.ptr, data.len);
        var run: u32 = 0;
        var i: usize = 0;
        while (i + 8 <= data.len) : (i += 8) {
            const chunk = data[i..][0..8];
            const ichunk = std.mem.readInt(u64, chunk, .little);
            if (ichunk == 0) {
                run += 8;
                continue;
            } else if (run > 0) {
                const run_extra: u32 = @ctz(ichunk) / 8;
                c.writeRun(run + run_extra);
                run = 0;
                if (run_extra > 0) {
                    run = @clz(ichunk) / 8;
                    for (chunk[run_extra .. 8 - run]) |b| c.literal(b);
                    continue;
                }
            }
            const run_start: u32 = @clz(ichunk) / 8;
            if (run_start > 0) {
                for (chunk[0 .. 8 - run_start]) |b| c.literal(b);
                run = run_start;
                continue;
            }
            const n0 = lengths[chunk[0]];
            const n1 = lengths[chunk[1]];
            const n2 = lengths[chunk[2]];
            const n3 = lengths[chunk[3]];
            const bits = @as(u64, codes[chunk[0]]) |
                (@as(u64, codes[chunk[1]]) << @intCast(n0)) |
                (@as(u64, codes[chunk[2]]) << @intCast(n0 + n1)) |
                (@as(u64, codes[chunk[3]]) << @intCast(n0 + n1 + n2));
            c.writeBits(bits, n0 + n1 + n2 + n3);
            const n4 = lengths[chunk[4]];
            const n5 = lengths[chunk[5]];
            const n6 = lengths[chunk[6]];
            const n7 = lengths[chunk[7]];
            const bits2 = @as(u64, codes[chunk[4]]) |
                (@as(u64, codes[chunk[5]]) << @intCast(n4)) |
                (@as(u64, codes[chunk[6]]) << @intCast(n4 + n5)) |
                (@as(u64, codes[chunk[7]]) << @intCast(n4 + n5 + n6));
            c.writeBits(bits2, n4 + n5 + n6 + n7);
        }
        if (run > 0) c.writeRun(run);
        for (data[i..]) |b| c.literal(b);
    }

    /// Ends the stream; returns its length.
    pub fn finish(c: *Compressor) usize {
        c.writeBits(codes[256], lengths[256]);
        if (c.nbits % 8 != 0) c.writeBits(0, 8 - c.nbits % 8);
        if (c.nbits > 0) {
            var tmp: [8]u8 = undefined;
            std.mem.writeInt(u64, &tmp, c.buffer, .little);
            @memcpy(c.out[c.pos..][0 .. c.nbits / 8], tmp[0 .. c.nbits / 8]);
            c.pos += c.nbits / 8;
            c.buffer = 0;
            c.nbits = 0;
        }
        std.mem.writeInt(u32, c.out[c.pos..][0..4], c.adler, .big);
        c.pos += 4;
        return c.pos;
    }
};

/// `StoredOnlyCompressor::compressed_size`.
pub fn storedSize(raw: usize) usize {
    const m: usize = std.math.maxInt(u16);
    return ((raw -| 1) / m) * (m + 5) + (raw % m + 5) + 6;
}

/// The most bytes `storeRows` writes for `raw` bytes (`storedSize` is
/// short by a block header when `raw` is a multiple of 65535).
pub fn storedCapacity(raw: usize) usize {
    return raw + 5 * (raw / std.math.maxInt(u16) + 1) + 6;
}

/// `StoredOnlyCompressor`: stored blocks of up to 65535 bytes. The data
/// is the `height` rows of `src`, each preceded by a 0 byte (the png
/// crate's fallback writes the rows unfiltered). `out` must hold
/// `storedCapacity` of it.
pub fn storeRows(out: []u8, src: []const u8, row_len: usize, height: usize) usize {
    const S = struct {
        out: []u8,
        pos: usize = 2,
        header_at: usize = 2,
        block_bytes: usize = 0,
        adler: u32 = 1,

        fn setHeader(s: *@This(), size: usize, last: bool) void {
            const n: u16 = @intCast(size);
            s.out[s.header_at..][0..5].* = .{ @intFromBool(last), @truncate(n), @truncate(n >> 8), @truncate(~n), @truncate(~n >> 8) };
        }

        fn write(s: *@This(), data_: []const u8) void {
            s.adler = codecs.deflate.libdeflate_adler32(s.adler, data_.ptr, data_.len);
            var data = data_;
            while (data.len > 0) {
                if (s.block_bytes == std.math.maxInt(u16)) {
                    s.setHeader(std.math.maxInt(u16), false);
                    s.header_at = s.pos;
                    s.pos += 5;
                    s.block_bytes = 0;
                }
                const n = @min(data.len, std.math.maxInt(u16) - s.block_bytes);
                @memcpy(s.out[s.pos..][0..n], data[0..n]);
                s.pos += n;
                s.block_bytes += n;
                data = data[n..];
            }
        }
    };
    var s: S = .{ .out = out };
    out[0] = 0x78;
    out[1] = 0x01;
    s.pos = 7;
    for (0..height) |y| {
        s.write(&.{0});
        s.write(src[y * row_len ..][0..row_len]);
    }
    s.setHeader(s.block_bytes, true);
    std.mem.writeInt(u32, out[s.pos..][0..4], s.adler, .big);
    return s.pos + 4;
}

test "fdeflate: streams inflate back" {
    var rng = std.Random.DefaultPrng.init(3);
    const r = rng.random();
    var data: [70000]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = if ((i / 37) % 3 == 0) 0 else if (i % 5 == 0) r.int(u8) else @truncate(i % 7);
    var out: [bound(data.len, 9) + 64]u8 = undefined;
    var c = Compressor.init(&out);
    var off: usize = 0;
    for ([_]usize{ 0, 1, 7, 8, 9, 300, 1000, 20000, data.len - 21325 }) |n| {
        c.writeData(data[off..][0..n]);
        off += n;
    }
    const len = c.finish();
    var back: [data.len]u8 = undefined;
    const d = codecs.deflate.libdeflate_alloc_decompressor() orelse return error.OutOfMemory;
    defer codecs.deflate.libdeflate_free_decompressor(d);
    var actual: usize = 0;
    try std.testing.expectEqual(codecs.deflate.Result.success, codecs.deflate.libdeflate_zlib_decompress(d, &out, len, &back, back.len, &actual));
    try std.testing.expectEqual(data.len, actual);
    try std.testing.expectEqualSlices(u8, &data, &back);

    // Stored: 170 rows of 400 bytes (more than one block).
    var stored: [storedSize(170 * 401)]u8 = undefined;
    const slen = storeRows(&stored, data[0 .. 170 * 400], 400, 170);
    try std.testing.expectEqual(stored.len, slen);
    var sback: [170 * 401]u8 = undefined;
    try std.testing.expectEqual(codecs.deflate.Result.success, codecs.deflate.libdeflate_zlib_decompress(d, &stored, slen, &sback, sback.len, &actual));
    try std.testing.expectEqual(sback.len, actual);
    for (0..170) |y| {
        try std.testing.expectEqual(@as(u8, 0), sback[y * 401]);
        try std.testing.expectEqualSlices(u8, data[y * 400 ..][0..400], sback[y * 401 + 1 ..][0..400]);
    }
}
