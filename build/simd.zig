//! The run-time CPU dispatch objects (see `src/simd.zig`): on an x86-64
//! target without AVX2 (the portable builds), `src/simd_entry.zig` is
//! compiled again for x86-64-v3 and x86-64-v4, and both objects are linked
//! into the module, which picks one at run time.

const std = @import("std");

pub fn addObjects(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const t = target.result;
    if (t.cpu.arch != .x86_64 or std.Target.x86.featureSetHas(t.cpu.features, .avx2)) return;
    const models = [_]*const std.Target.Cpu.Model{ &std.Target.x86.cpu.x86_64_v3, &std.Target.x86.cpu.x86_64_v4 };
    for (models) |model| {
        var query = target.query;
        query.cpu_model = .{ .explicit = model };
        query.cpu_features_add = .empty;
        query.cpu_features_sub = .empty;
        const obj = b.addObject(.{
            .name = b.fmt("simd_{s}", .{model.name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/simd_entry.zig"),
                .target = b.resolveTargetQuery(query),
                .optimize = optimize,
                .link_libc = true,
                .pic = true,
            }),
        });
        module.addObject(obj);
    }
}
