//! Run-time CPU dispatch for the `@Vector` kernels.
//!
//! The portable x86-64 binaries target baseline x86-64 (SSE2), and Zig has
//! no per-function target features. So `build.zig` compiles
//! `src/simd_entry.zig` (the hot kernels of this file's `Kernels` table)
//! a second and third time, for x86-64-v3 (AVX2, FMA, BMI2) and x86-64-v4
//! (AVX-512), as separate objects linked into the same addon, each
//! exporting a function that returns its table, under its own name.
//! `get()` picks the best table the CPU and the OS support (CPUID and
//! XGETBV, once). Native builds (a host build, or a target that already
//! has AVX2) and the other architectures use the kernels compiled into
//! the addon itself.
//!
//! Every kernel computes the same bytes at every level: they are integer
//! code, or float code without contraction (Zig's default float mode
//! never fuses a multiply and an add into an FMA; where upstream fuses,
//! `@mulAdd` is exact at every level). `NZI_SIMD=baseline` (or
//! `x86-64-v3`) in the environment caps the level, for tests.

const std = @import("std");
const builtin = @import("builtin");
const resize = @import("resize.zig");
const png = @import("png.zig");
const quantize = @import("quantize.zig");
const ops = @import("ops.zig");

/// The dispatched kernels, as C-ABI function pointers: the tables come
/// from different compilations.
pub const Kernels = extern struct {
    /// Name of the level, for diagnostics.
    name: [*:0]const u8,
    fast_vert: *const fn (*const resize.FastVertArgs) callconv(.c) void,
    fast_horiz: *const fn (*const resize.FastHorizArgs) callconv(.c) void,
    resize_vert_u8: *const fn (*const resize.ResizeVertArgs) callconv(.c) void,
    resize_vert_u16: *const fn (*const resize.ResizeVertArgs) callconv(.c) void,
    resize_vert_f32: *const fn (*const resize.ResizeVertArgs) callconv(.c) void,
    png_filter: *const fn (*const png.FilterArgs) callconv(.c) void,
    quantize: *const fn (*quantize.QuantizeArgs) callconv(.c) void,
    blur: *const fn (*ops.BlurArgs) callconv(.c) void,
};

/// This compilation's table.
pub fn table(comptime name: [:0]const u8) Kernels {
    return .{
        .name = name,
        .fast_vert = &resize.fastVertC,
        .fast_horiz = &resize.fastHorizC,
        .resize_vert_u8 = &resize.ResizeVert(u8).run,
        .resize_vert_u16 = &resize.ResizeVert(u16).run,
        .resize_vert_f32 = &resize.ResizeVert(f32).run,
        .png_filter = &png.filterRowC,
        .quantize = &quantize.quantizeC,
        .blur = &ops.blurC,
    };
}

const is_x86_64 = builtin.cpu.arch == .x86_64;

fn hasX86(comptime f: std.Target.x86.Feature) bool {
    return is_x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, f);
}

/// Whether this build carries the x86-64-v3 / v4 objects: an x86-64
/// target without AVX2 (what `build.zig` checks too).
pub const has_levels = is_x86_64 and !hasX86(.avx2);

/// Bytes in one vector register of this compilation's target.
pub const vector_bytes: usize = if (hasX86(.avx512bw)) 64 else if (hasX86(.avx2)) 32 else 16;

const base_table = table("baseline");
extern fn nzi_simd_x86_64_v3() callconv(.c) *const Kernels;
extern fn nzi_simd_x86_64_v4() callconv(.c) *const Kernels;

pub const Level = enum { baseline, x86_64_v3, x86_64_v4 };

var chosen: std.atomic.Value(?*const Kernels) = .init(null);

/// The kernels for this CPU.
pub fn get() *const Kernels {
    if (!has_levels) return &base_table;
    if (chosen.load(.monotonic)) |t| return t;
    // NZI_SIMD=baseline / x86-64-v3 caps the level.
    var level = cpuLevel();
    if (std.c.getenv("NZI_SIMD")) |v| {
        const cap = std.mem.span(v);
        if (std.mem.eql(u8, cap, "baseline")) level = .baseline;
        if (std.mem.eql(u8, cap, "x86-64-v3") and level == .x86_64_v4) level = .x86_64_v3;
    }
    const t = tableOf(level);
    chosen.store(t, .monotonic);
    return t;
}

fn tableOf(level: Level) *const Kernels {
    if (!has_levels) return &base_table;
    return switch (level) {
        .baseline => &base_table,
        .x86_64_v3 => nzi_simd_x86_64_v3(),
        .x86_64_v4 => nzi_simd_x86_64_v4(),
    };
}

/// Every table this CPU can run, the baseline first (for the tests that
/// compare them).
pub fn available(buf: *[3]*const Kernels) []*const Kernels {
    const top = cpuLevel();
    var n: usize = 0;
    for ([_]Level{ .baseline, .x86_64_v3, .x86_64_v4 }) |l| {
        if (@intFromEnum(l) > @intFromEnum(top)) break;
        buf[n] = tableOf(l);
        n += 1;
    }
    return buf[0..n];
}

/// The highest level the CPU and the OS support: x86-64-v3 needs AVX2,
/// FMA, BMI1/2, F16C, LZCNT, MOVBE (and what v2 has) with the AVX state
/// enabled in XCR0; v4 adds AVX-512 F/BW/CD/DQ/VL and the AVX-512 state.
pub fn cpuLevel() Level {
    if (!has_levels) return .baseline;
    const l0 = cpuid(0, 0);
    if (l0.eax < 7) return .baseline;
    const l1 = cpuid(1, 0);
    const l7 = cpuid(7, 0);
    const ext = cpuid(0x80000000, 0);
    const e1 = if (ext.eax >= 0x80000001) cpuid(0x80000001, 0) else CpuidLeaf{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 };
    const v2_ok = hasBits(l1.ecx, &.{ 0, 9, 13, 19, 20, 23 }) and hasBits(e1.ecx, &.{0});
    // FMA, MOVBE, XSAVE, OSXSAVE, AVX, F16C; BMI1, AVX2, BMI2; LZCNT.
    const v3_ok = v2_ok and hasBits(l1.ecx, &.{ 12, 22, 26, 27, 28, 29 }) and hasBits(l7.ebx, &.{ 3, 5, 8 }) and hasBits(e1.ecx, &.{5});
    if (!v3_ok) return .baseline;
    const xcr0 = xgetbv();
    if (xcr0 & 0b110 != 0b110) return .baseline;
    // AVX-512 F, DQ, CD, BW, VL. (macOS enables the AVX-512 state on
    // first use, so XCR0 does not show it before.)
    const v4_ok = hasBits(l7.ebx, &.{ 16, 17, 28, 30, 31 }) and
        (builtin.os.tag.isDarwin() or xcr0 & 0b1110_0000 == 0b1110_0000);
    return if (v4_ok) .x86_64_v4 else .x86_64_v3;
}

fn hasBits(v: u32, bits: []const u5) bool {
    for (bits) |b| if ((v >> b) & 1 == 0) return false;
    return true;
}

const CpuidLeaf = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };

fn cpuid(leaf: u32, sub: u32) CpuidLeaf {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
          [_] "={edx}" (edx),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (sub),
    );
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
}

fn xgetbv() u32 {
    return asm volatile ("xor %%ecx, %%ecx\n\txgetbv"
        : [_] "={eax}" (-> u32),
        :
        : .{ .edx = true, .ecx = true });
}

// --- helpers for the kernels ---------------------------------------------------------

/// Whether every lane of `v` is `c`. On WebAssembly LLVM gathers a mask of
/// more than 16 lanes bit by bit; there the vector is first folded to 16
/// lanes (one `any_true`).
pub inline fn allEqual(comptime n: usize, v: @Vector(n, u8), c: u8) bool {
    if (comptime !builtin.cpu.arch.isWasm() or n <= 16) return @reduce(.And, v == @as(@Vector(n, u8), @splat(c)));
    var x: [n]u8 = v ^ @as(@Vector(n, u8), @splat(c));
    comptime var len = n;
    inline while (len > 16) : (len /= 2) {
        const h = len / 2;
        const lo: @Vector(h, u8) = x[0..h].*;
        const hi: @Vector(h, u8) = x[h..len].*;
        x[0..h].* = lo | hi;
    }
    const folded: @Vector(16, u8) = x[0..16].*;
    return @reduce(.And, folded == @as(@Vector(16, u8), @splat(0)));
}

/// `@floatFromInt` of u8 / u16 lanes. On WebAssembly LLVM converts such
/// lanes one by one (it folds a widening to i32 back into an unsigned
/// conversion that SIMD128 lacks); there the lanes are widened and placed
/// in the mantissa of 2^23 instead, which gives the same exact values.
pub inline fn toF32(comptime n: usize, comptime T: type, v: @Vector(n, T)) @Vector(n, f32) {
    if (comptime !builtin.cpu.arch.isWasm() or T == f32) return @floatFromInt(v);
    comptime std.debug.assert(@bitSizeOf(T) <= 16);
    const bits = @as(@Vector(n, u32), v) | @as(@Vector(n, u32), @splat(0x4B00_0000));
    return @as(@Vector(n, f32), @bitCast(bits)) - @as(@Vector(n, f32), @splat(8388608.0));
}

/// `pmaddwd`: lane `i` is `a[2i] * b[2i] + a[2i + 1] * b[2i + 1]`, in i32.
pub inline fn madd(comptime n: usize, a: @Vector(2 * n, i16), b: @Vector(2 * n, i16)) @Vector(n, i32) {
    // (The LLVM intrinsics need the LLVM backend: Zig's own x86-64 backend
    // compiles debug builds. Not on Windows: Zig 0.17.1 lowers the vector
    // arguments of these extern declarations with the Win64 C ABI and
    // writes bitcode LLVM rejects, "Invalid type". LLVM matches the generic
    // form to `pmaddwd` there too.)
    if (comptime is_x86_64 and builtin.zig_backend == .stage2_llvm and builtin.os.tag != .windows) {
        if (comptime hasX86(.avx512bw) and n % 16 == 0) return maddChunks(n, 16, a, b);
        if (comptime hasX86(.avx2) and n % 8 == 0) return maddChunks(n, 8, a, b);
        if (comptime n % 4 == 0) return maddChunks(n, 4, a, b);
    }
    // WebAssembly SIMD128: `i32x4.dot_i16x8_s`, the same operation.
    if (comptime is_wasm_simd and n % 4 == 0) return maddChunks(n, 4, a, b);
    return maddGeneric(n, a, b);
}

pub inline fn maddGeneric(comptime n: usize, a: @Vector(2 * n, i16), b: @Vector(2 * n, i16)) @Vector(n, i32) {
    const even = comptime evenOdd(n, 0);
    const odd = comptime evenOdd(n, 1);
    const ae: @Vector(n, i32) = @shuffle(i16, a, undefined, even);
    const ao: @Vector(n, i32) = @shuffle(i16, a, undefined, odd);
    const be: @Vector(n, i32) = @shuffle(i16, b, undefined, even);
    const bo: @Vector(n, i32) = @shuffle(i16, b, undefined, odd);
    return ae * be + ao * bo;
}

fn evenOdd(comptime n: usize, comptime first: usize) [n]i32 {
    @setEvalBranchQuota(100_000);
    var m: [n]i32 = undefined;
    for (0..n) |i| m[i] = @intCast(2 * i + first);
    return m;
}

extern fn @"llvm.x86.sse2.pmadd.wd"(@Vector(8, i16), @Vector(8, i16)) @Vector(4, i32);
extern fn @"llvm.x86.avx2.pmadd.wd"(@Vector(16, i16), @Vector(16, i16)) @Vector(8, i32);
extern fn @"llvm.x86.avx512.pmaddw.d.512"(@Vector(32, i16), @Vector(32, i16)) @Vector(16, i32);

extern fn @"llvm.wasm.dot"(@Vector(8, i16), @Vector(8, i16)) @Vector(4, i32);

const is_wasm_simd = builtin.cpu.arch.isWasm() and builtin.zig_backend == .stage2_llvm and
    std.Target.wasm.featureSetHas(builtin.cpu.features, .simd128);

inline fn maddNative(comptime m: usize, a: @Vector(2 * m, i16), b: @Vector(2 * m, i16)) @Vector(m, i32) {
    if (is_wasm_simd) return @"llvm.wasm.dot"(a, b);
    return switch (m) {
        4 => @"llvm.x86.sse2.pmadd.wd"(a, b),
        8 => @"llvm.x86.avx2.pmadd.wd"(a, b),
        16 => @"llvm.x86.avx512.pmaddw.d.512"(a, b),
        else => unreachable,
    };
}

inline fn maddChunks(comptime n: usize, comptime m: usize, a: @Vector(2 * n, i16), b: @Vector(2 * n, i16)) @Vector(n, i32) {
    if (n == m) return maddNative(m, a, b);
    const aa: [2 * n]i16 = a;
    const bb: [2 * n]i16 = b;
    var out: [n]i32 = undefined;
    inline for (0..n / m) |c| {
        const r = maddNative(m, aa[c * 2 * m ..][0 .. 2 * m].*, bb[c * 2 * m ..][0 .. 2 * m].*);
        out[c * m ..][0..m].* = r;
    }
    return out;
}

test "madd matches the scalar formula" {
    var a: [64]i16 = undefined;
    var b: [64]i16 = undefined;
    for (0..64) |i| {
        a[i] = @intCast(@as(i32, @intCast(i * 37 % 256)));
        b[i] = @intCast(@as(i32, @intCast(i * 7919 % 65536)) - 32768);
    }
    inline for (.{ 4, 8, 16, 32 }) |n| {
        const r: [n]i32 = madd(n, a[0 .. 2 * n].*, b[0 .. 2 * n].*);
        const g: [n]i32 = maddGeneric(n, a[0 .. 2 * n].*, b[0 .. 2 * n].*);
        for (0..n) |i| {
            const e = @as(i32, a[2 * i]) * b[2 * i] + @as(i32, a[2 * i + 1]) * b[2 * i + 1];
            try std.testing.expectEqual(e, r[i]);
            try std.testing.expectEqual(e, g[i]);
        }
    }
}

const is_wasm = builtin.cpu.arch.isWasm();

/// `@round` (halves away from zero). WebAssembly has no such instruction
/// (`nearest` rounds halves to even) and LLVM calls `roundf` there; a
/// truncation and two compares give the same value for every input
/// (`v - @trunc(v)` is exact). Elsewhere `@round` as is.
pub inline fn round(v: anytype) @TypeOf(v) {
    if (!is_wasm) return @round(v);
    const t = @trunc(v);
    const d = v - t;
    return if (d >= 0.5) t + 1 else if (d <= -0.5) t - 1 else t;
}

/// `std.math.clamp(v, lo, hi)` of a float with `lo <= hi`, for a result
/// that is then converted to an integer. On WebAssembly `@min` / `@max` of
/// floats are calls to `fminf` / `fmaxf` (the instructions propagate NaN);
/// these compares give the same value (a NaN `v` gives `hi`, as
/// `@max(lo, @min(v, hi))` does), up to the sign of a zero.
pub inline fn clampF(v: anytype, lo: @TypeOf(v), hi: @TypeOf(v)) @TypeOf(v) {
    if (!is_wasm) return std.math.clamp(v, lo, hi);
    const m = if (v < hi) v else hi;
    return if (m > lo) m else lo;
}
