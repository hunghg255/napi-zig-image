//! Root of the extra kernel objects `build.zig` compiles for x86-64-v3 and
//! x86-64-v4 (see `simd.zig`): exports this compilation's kernel table
//! under the name of its level.

const std = @import("std");
const builtin = @import("builtin");
const simd = @import("simd.zig");

const level = if (std.Target.x86.featureSetHas(builtin.cpu.features, .avx512bw)) "x86_64_v4" else "x86_64_v3";

const kernels: simd.Kernels = simd.table(level);

comptime {
    @export(&kernels, .{ .name = "nzi_simd_" ++ level, .visibility = .hidden });
}
