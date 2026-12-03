//! The C library's `sin`, `cos` and `exp`, which upstream's Rust code calls
//! (`f32::sin` and friends are libm calls), for the kernels whose results
//! must match it bit for bit.
//!
//! `@sin` and friends normally become calls to libm too, but not always on
//! Linux: Zig's compiler_rt defines weak `sinf`, `sin`, `cos`, `exp`, ...,
//! and once anything pulls compiler_rt into the link (on aarch64, libc++'s
//! `long double` code needs its `__lttf2`), those local definitions win
//! over glibc's. On aarch64 they differ from glibc in about 0.1% of inputs,
//! enough for a Lanczos3 weight, and a resized pixel, to land 1 apart.
//! So on glibc the functions are looked up in the C library at run time.
//! Elsewhere (macOS, Windows, musl) the builtins already call the C
//! library, or there is nothing better to call.

const std = @import("std");
const builtin = @import("builtin");

const use_dlsym = builtin.os.tag == .linux and builtin.abi.isGnu();

fn Lookup(comptime T: type, comptime name: [:0]const u8, comptime fallback: fn (T) T) type {
    return struct {
        const Fn = *const fn (T) callconv(.c) T;
        var cached: std.atomic.Value(?Fn) = .init(null);

        fn resolve() Fn {
            if (cached.load(.monotonic)) |f| return f;
            // RTLD_DEFAULT: the symbol libm exports, not this library's
            // local copy (compiler_rt's is not in the dynamic symbol table).
            const f: Fn = if (std.c.dlsym(null, name)) |p| @ptrCast(@alignCast(p)) else &wrap;
            cached.store(f, .monotonic);
            return f;
        }

        fn wrap(x: T) callconv(.c) T {
            return fallback(x);
        }

        inline fn call(x: T) T {
            if (!use_dlsym) return fallback(x);
            return resolve()(x);
        }
    };
}

fn builtinSin(comptime T: type) fn (T) T {
    return struct {
        fn f(x: T) T {
            return @sin(x);
        }
    }.f;
}

fn builtinCos(comptime T: type) fn (T) T {
    return struct {
        fn f(x: T) T {
            return @cos(x);
        }
    }.f;
}

fn builtinExp(comptime T: type) fn (T) T {
    return struct {
        fn f(x: T) T {
            return @exp(x);
        }
    }.f;
}

pub inline fn sinf(x: f32) f32 {
    return Lookup(f32, "sinf", builtinSin(f32)).call(x);
}

pub inline fn sin(x: f64) f64 {
    return Lookup(f64, "sin", builtinSin(f64)).call(x);
}

pub inline fn cos(x: f64) f64 {
    return Lookup(f64, "cos", builtinCos(f64)).call(x);
}

pub inline fn expf(x: f32) f32 {
    return Lookup(f32, "expf", builtinExp(f32)).call(x);
}

test "the C library's functions, looked up once" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.84147098), sinf(1), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5403023058681398), cos(1), 1e-15);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8414709848078965), sin(1), 1e-15);
    try std.testing.expectApproxEqAbs(@as(f32, 2.7182817), expf(1), 1e-6);
    if (!use_dlsym) return;
    const L = Lookup(f32, "sinf", builtinSin(f32));
    try std.testing.expect(L.resolve() != &L.wrap);
}
