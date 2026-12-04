//! Adler-32 with 128-bit vectors, for WebAssembly: libdeflate has SIMD
//! versions for x86 and ARM only, and its portable one is a sizeable part
//! of a PNG decode there (it checks every zlib stream). The WebAssembly
//! build exports this as `libdeflate_adler32` in place of libdeflate's.

const std = @import("std");
const builtin = @import("builtin");
const simd = @import("simd.zig");

const divisor = 65521;
/// The most bytes (a multiple of 16) after which the sums still fit in
/// 32 bits, as libdeflate's MAX_CHUNK_LEN (5552).
const block = 5552 & ~@as(usize, 15);

/// Byte weights within 16 bytes: 16 for the first down to 1.
const weights_lo: @Vector(8, i16) = .{ 16, 15, 14, 13, 12, 11, 10, 9 };
const weights_hi: @Vector(8, i16) = .{ 8, 7, 6, 5, 4, 3, 2, 1 };
const ones: @Vector(8, i16) = @splat(1);

pub fn adler32(adler: u32, data: []const u8) u32 {
    var s1: u32 = adler & 0xffff;
    var s2: u32 = adler >> 16;
    var p = data;
    while (p.len >= 16) {
        const n = @min(p.len, block) & ~@as(usize, 15);
        // Over the block: s2 gains n * s1 plus every byte times the number
        // of bytes from it to the end; s1 gains every byte.
        var v_s1: @Vector(4, i32) = @splat(0);
        var v_prev: @Vector(4, i32) = @splat(0);
        var v_s2: @Vector(4, i32) = @splat(0);
        var i: usize = 0;
        while (i < n) : (i += 16) {
            const bytes: @Vector(16, u8) = p[i..][0..16].*;
            const lo: @Vector(8, i16) = @intCast(@shuffle(u8, bytes, undefined, [8]i32{ 0, 1, 2, 3, 4, 5, 6, 7 }));
            const hi: @Vector(8, i16) = @intCast(@shuffle(u8, bytes, undefined, [8]i32{ 8, 9, 10, 11, 12, 13, 14, 15 }));
            v_prev += v_s1;
            v_s1 += simd.madd(4, lo, ones) + simd.madd(4, hi, ones);
            v_s2 += simd.madd(4, lo, weights_lo) + simd.madd(4, hi, weights_hi);
        }
        const sum1: u32 = @bitCast(@reduce(.Add, v_s1));
        const prev: u32 = @bitCast(@reduce(.Add, v_prev));
        const sum2: u32 = @bitCast(@reduce(.Add, v_s2));
        s2 = (s2 + @as(u32, @intCast(n)) * s1 + 16 * prev + sum2) % divisor;
        s1 = (s1 + sum1) % divisor;
        p = p[n..];
    }
    for (p) |b| {
        s1 += b;
        s2 += s1;
    }
    return (s2 % divisor) << 16 | (s1 % divisor);
}

comptime {
    if (builtin.cpu.arch.isWasm()) @export(&libdeflateAdler32, .{ .name = "libdeflate_adler32" });
}

fn libdeflateAdler32(adler: u32, buffer: ?[*]const u8, len: usize) callconv(.c) u32 {
    const p = buffer orelse return 1;
    return adler32(adler, p[0..len]);
}

test adler32 {
    var buf: [20000]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(7);
    for (&buf, 0..) |*b, i| b.* = if (i % 3 == 0) 255 else rng.random().int(u8);
    for ([_]usize{ 0, 1, 15, 16, 17, 31, 5535, 5536, 5537, 5552, 11104, 11200, 20000 }) |len| {
        for ([_]u32{ 1, 0xfff0_fff0, 0x1234_5678 % (divisor << 16) }) |start| {
            var h: std.hash.Adler32 = .{ .adler = start };
            h.update(buf[0..len]);
            try std.testing.expectEqual(h.adler, adler32(start, buf[0..len]));
        }
    }
    @memset(&buf, 255);
    var h: std.hash.Adler32 = .{};
    h.update(&buf);
    try std.testing.expectEqual(h.adler, adler32(1, &buf));
}
