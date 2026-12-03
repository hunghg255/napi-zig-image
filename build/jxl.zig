//! Builds the libjxl decoder (with Highway and skcms) as a static library,
//! with Zig's C++ compiler: no CMake. Used by `build.zig`.
//!
//! Decoder only, without JPEG reconstruction and box decoding (so without
//! brotli): upstream reads neither the `jbrd` nor the Exif boxes. Colour
//! management is libjxl's skcms CMS (baseline, portable code).
//!
//! Highway picks the SIMD target at run time: SSE2, SSE4 and AVX2 on
//! x86-64 (SSSE3 and the AVX-512 targets are left out for size; upstream's
//! jxl-rs has SSE4.2 and AVX2 kernels), Neon only on AArch64 (static
//! dispatch, no SVE).

const std = @import("std");

pub fn addLibrary(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "jxl",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
            .pic = true,
        }),
    });
    const m = lib.root_module;
    const t = target.result;
    m.addIncludePath(b.path("deps/libjxl/config"));
    m.addIncludePath(b.path("deps/libjxl/lib/include"));
    m.addIncludePath(b.path("deps/libjxl/lib"));
    m.addIncludePath(b.path("deps/libjxl"));
    m.addIncludePath(b.path("deps/highway"));
    m.addIncludePath(b.path("deps/skcms"));
    m.addCMacro("JPEGXL_ENABLE_SKCMS", "1");
    m.addCMacro("JPEGXL_ENABLE_BOXES", "0");
    m.addCMacro("JPEGXL_ENABLE_TRANSCODE_JPEG", "0");
    m.addCMacro("JXL_STATIC_DEFINE", "1");
    m.addCMacro("HWY_STATIC_DEFINE", "1");
    m.addCMacro("SKCMS_DISABLE_HSW", "1");
    m.addCMacro("SKCMS_DISABLE_SKX", "1");
    switch (t.cpu.arch) {
        .x86_64 => m.addCMacro("HWY_DISABLED_TARGETS", "(HWY_SSSE3|HWY_AVX3|HWY_AVX3_DL|HWY_AVX3_ZEN4|HWY_AVX3_SPR)"),
        else => m.addCMacro("HWY_COMPILE_ONLY_STATIC", "1"),
    }
    const cxx: []const []const u8 = &.{ "-std=c++17", "-fno-exceptions", "-fno-sanitize=undefined", "-Wno-everything", "-fmerge-all-constants" };
    m.addCSourceFiles(.{ .root = b.path("deps/libjxl/lib"), .files = &libjxl_files, .flags = cxx });
    m.addCSourceFiles(.{ .root = b.path("deps/highway"), .files = &.{ "hwy/abort.cc", "hwy/targets.cc", "hwy/per_target.cc", "hwy/print.cc", "hwy/aligned_allocator.cc" }, .flags = cxx });
    m.addCSourceFiles(.{ .root = b.path("deps/skcms"), .files = &.{ "skcms.cc", "src/skcms_TransformBaseline.cc" }, .flags = cxx });
    m.addCSourceFiles(.{ .root = b.path("src/c"), .files = &.{"jxl.c"}, .flags = &.{ "-std=c11", "-fno-sanitize=undefined", "-Wno-everything" } });
    return lib;
}

const libjxl_files = [_][]const u8{
    "jxl/ac_strategy.cc",
    "jxl/alpha.cc",
    "jxl/ans_common.cc",
    "jxl/blending.cc",
    "jxl/chroma_from_luma.cc",
    "jxl/cms/jxl_cms.cc",
    "jxl/coeff_order.cc",
    "jxl/color_encoding_internal.cc",
    "jxl/compressed_dc.cc",
    "jxl/convolve_slow.cc",
    "jxl/convolve_symmetric5.cc",
    "jxl/dct_scales.cc",
    "jxl/dec_ans.cc",
    "jxl/dec_bit_reader.cc",
    "jxl/dec_cache.cc",
    "jxl/dec_context_map.cc",
    "jxl/dec_external_image.cc",
    "jxl/dec_frame.cc",
    "jxl/dec_group.cc",
    "jxl/dec_group_border.cc",
    "jxl/dec_huffman.cc",
    "jxl/dec_modular.cc",
    "jxl/dec_noise.cc",
    "jxl/dec_patch_dictionary.cc",
    "jxl/dec_xyb.cc",
    "jxl/decode.cc",
    "jxl/entropy_coder.cc",
    "jxl/epf.cc",
    "jxl/fields.cc",
    "jxl/frame_header.cc",
    "jxl/headers.cc",
    "jxl/huffman_table.cc",
    "jxl/icc_codec.cc",
    "jxl/icc_codec_common.cc",
    "jxl/image.cc",
    "jxl/image_bundle.cc",
    "jxl/image_metadata.cc",
    "jxl/image_ops.cc",
    "jxl/loop_filter.cc",
    "jxl/luminance.cc",
    "jxl/memory_manager_internal.cc",
    "jxl/modular/encoding/dec_ma.cc",
    "jxl/modular/encoding/encoding.cc",
    "jxl/modular/modular_image.cc",
    "jxl/modular/transform/palette.cc",
    "jxl/modular/transform/rct.cc",
    "jxl/modular/transform/squeeze.cc",
    "jxl/modular/transform/squeeze_params.cc",
    "jxl/modular/transform/transform.cc",
    "jxl/opsin_params.cc",
    "jxl/passes_state.cc",
    "jxl/quant_weights.cc",
    "jxl/quantizer.cc",
    "jxl/render_pipeline/low_memory_render_pipeline.cc",
    "jxl/render_pipeline/render_pipeline.cc",
    "jxl/render_pipeline/render_pipeline_stage.cc",
    "jxl/render_pipeline/simple_render_pipeline.cc",
    "jxl/render_pipeline/stage_blending.cc",
    "jxl/render_pipeline/stage_chroma_upsampling.cc",
    "jxl/render_pipeline/stage_cms.cc",
    "jxl/render_pipeline/stage_epf.cc",
    "jxl/render_pipeline/stage_from_linear.cc",
    "jxl/render_pipeline/stage_gaborish.cc",
    "jxl/render_pipeline/stage_noise.cc",
    "jxl/render_pipeline/stage_patches.cc",
    "jxl/render_pipeline/stage_splines.cc",
    "jxl/render_pipeline/stage_spot.cc",
    "jxl/render_pipeline/stage_to_linear.cc",
    "jxl/render_pipeline/stage_tone_mapping.cc",
    "jxl/render_pipeline/stage_upsampling.cc",
    "jxl/render_pipeline/stage_write.cc",
    "jxl/render_pipeline/stage_xyb.cc",
    "jxl/render_pipeline/stage_ycbcr.cc",
    "jxl/simd_util.cc",
    "jxl/splines.cc",
    "jxl/toc.cc",
};
