const std = @import("std");
const napi = @import("napi");
const avif = @import("build/avif.zig");
const svg = @import("build/svg.zig");
const jxl = @import("build/jxl.zig");
const simd_build = @import("build/simd.zig");

pub fn build(b: *std.Build) void {
    const target = wasmFeatures(b, b.standardTargetOptions(.{}));
    const optimize = b.standardOptimizeOption(.{});
    // -Ddynamic-host: resolve every Node-API function in the host process
    // when the addon is loaded instead of binding them as imports (the
    // setup tested with Electron).
    const dynamic_host = b.option(bool, "dynamic-host", "Bind Node-API at load time (Electron, renamed hosts)") orelse false;
    // The C codecs are optimized even in a debug build of the addon: they
    // are third-party code, slow unoptimized, and not what one debugs here.
    const c_optimize = b.option(std.builtin.OptimizeMode, "c-optimize", "Optimize mode of the vendored C libraries (default: ReleaseFast)") orelse .fast;
    // mozjpeg's x86 SIMD is NASM assembly: built when `nasm` is found (or
    // forced off). Without it the JPEG codec still works, about 2-4x slower.
    const jpeg_simd = b.option(bool, "jpeg-simd", "Build the x86-64 NASM SIMD of mozjpeg and libaom (needs nasm)");

    const codecs = deps.addCodecs(b, target, c_optimize, jpeg_simd);
    // libavif + libaom (build/avif.zig).
    const avif_lib = avif.addLibrary(b, target, c_optimize, jpeg_simd);
    // lunasvg + plutovg (build/svg.zig).
    const svg_lib = svg.addLibrary(b, target, c_optimize);
    // The libjxl decoder, Highway and skcms (build/jxl.zig), in C++.
    const jxl_lib = jxl.addLibrary(b, target, c_optimize);

    const addon = napi.addAddon(b, .{
        .name = "napi-zig-image",
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .napi = b.dependency("napi", .{}),
        .host_binding = if (dynamic_host) .dynamic else .import,
        // The codecs use the C library (malloc, setjmp, ...), Windows too.
        .link_libc = true,
        // The generated declarations type the enums as plain numbers; the
        // published `index.d.ts` is written by hand (napi-rs style enums).
        .dts = "binding.d.ts",
        // WebAssembly: room for large images (upstream's wasm build allows
        // 4 GiB as well).
        .wasm_initial_memory = 64 << 20,
        .wasm_max_memory = 4 << 30,
    });
    addon.module.linkLibrary(codecs);
    addon.module.linkLibrary(avif_lib);
    addon.module.linkLibrary(svg_lib);
    addon.module.linkLibrary(jxl_lib);
    // The x86-64-v3 / v4 kernels (build/simd.zig).
    simd_build.addObjects(b, addon.module, target, optimize);
    // (An object of the addon itself, so that it is linked before libc.a.)
    if (target.result.cpu.arch.isWasm()) addon.module.addCSourceFile(.{ .file = b.path("src/c/wasm_preopens.c"), .flags = &.{"-Wno-everything"} });
    // Installs napi-zig-image.node and binding.d.ts into the prefix (zig-out/).
    addon.install(b);

    // `zig build test`: the Zig unit tests (codecs, pixel operations).
    const unit = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    unit.root_module.linkLibrary(codecs);
    unit.root_module.linkLibrary(avif_lib);
    unit.root_module.linkLibrary(svg_lib);
    unit.root_module.linkLibrary(jxl_lib);
    simd_build.addObjects(b, unit.root_module, target, optimize);
    const test_step = b.step("test", "Run the Zig unit tests");
    test_step.dependOn(&b.addRunArtifact(unit).step);
}

/// WebAssembly: the exception-handling proposal (setjmp / longjmp in the C
/// codecs) and 128-bit SIMD (libwebp, Highway / libjxl and the Zig
/// `@Vector` kernels), on top of the target napi-zig asks for. Every engine
/// that runs threaded wasm (shared memory) has both: Node.js 16.4+, Bun,
/// Deno, Chrome 95+, Firefox 100+, Safari 16.4+.
fn wasmFeatures(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.ResolvedTarget {
    if (!target.result.cpu.arch.isWasm()) return target;
    var query = target.query;
    query.cpu_features_add.addFeatureSet(std.Target.wasm.featureSet(&.{ .exception_handling, .simd128 }));
    return b.resolveTargetQuery(query);
}

const deps = struct {
    fn flagsWith(b: *std.Build, flags: []const []const u8, flag: []const u8) []const []const u8 {
        return std.mem.concat(b.allocator, []const u8, &.{ flags, &.{flag} }) catch @panic("OOM");
    }

    fn addCodecs(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, jpeg_simd_opt: ?bool) *std.Build.Step.Compile {
        const lib = b.addLibrary(.{
            .linkage = .static,
            .name = "codecs",
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                // (The addon is a shared library.)
                .pic = true,
            }),
        });
        const m = lib.root_module;
        const arch = target.result.cpu.arch;
        const is_x86 = arch == .x86_64 or arch == .x86;
        const common: []const []const u8 = &.{ "-fno-sanitize=undefined", "-Wno-everything" };
        // Zig compiles C at -O2 in release modes; upstream's codecs are built
        // at -O3, which is faster for these.
        const o3: []const []const u8 = if (optimize == .fast or optimize == .safe) &.{ "-fno-sanitize=undefined", "-Wno-everything", "-O3" } else common;

        // --- libdeflate ---------------------------------------------------
        m.addIncludePath(b.path("deps/libdeflate"));
        // (WebAssembly: Adler-32 is src/adler32.zig's.)
        m.addCSourceFiles(.{ .root = b.path("deps/libdeflate"), .files = &libdeflate_files, .flags = o3 });
        if (!arch.isWasm()) m.addCSourceFiles(.{ .root = b.path("deps/libdeflate"), .files = &.{"lib/adler32.c"}, .flags = o3 });

        // --- libwebp ------------------------------------------------------
        m.addIncludePath(b.path("deps/libwebp"));
        m.addIncludePath(b.path("deps/libwebp/src"));
        m.addCSourceFiles(.{ .root = b.path("deps/libwebp"), .files = &webp_files, .flags = o3 });
        if (is_x86) {
            // Selected at run time (VP8GetCPUInfo), as libwebp's CMake build does.
            m.addCMacro("WEBP_HAVE_SSE41", "1");
            m.addCMacro("WEBP_HAVE_AVX2", "1");
            m.addCSourceFiles(.{ .root = b.path("deps/libwebp"), .files = &webp_sse41_files, .flags = flagsWith(b, o3, "-msse4.1") });
            m.addCSourceFiles(.{ .root = b.path("deps/libwebp"), .files = &webp_avx2_files, .flags = flagsWith(b, o3, "-mavx2") });
        } else {
            m.addCSourceFiles(.{ .root = b.path("deps/libwebp"), .files = &(webp_sse41_files ++ webp_avx2_files), .flags = o3 });
        }

        // --- mozjpeg ------------------------------------------------------
        m.addIncludePath(b.path("deps/mozjpeg/config"));
        m.addIncludePath(b.path("deps/mozjpeg"));
        m.addCSourceFiles(.{ .root = b.path("deps/mozjpeg"), .files = &mozjpeg_files, .flags = o3 });
        const simd = jpegSimd(b, lib, target, jpeg_simd_opt);
        if (!simd) {
            // WebAssembly: our SIMD128 IDCT and color conversion (src/c/jsimd_wasm.c,
            // which wraps jsimd_none.c).
            if (arch.isWasm()) {
                m.addCSourceFiles(.{ .root = b.path("src/c"), .files = &.{"jsimd_wasm.c"}, .flags = o3 });
            } else {
                m.addCSourceFiles(.{ .root = b.path("deps/mozjpeg"), .files = &.{"jsimd_none.c"}, .flags = common });
            }
        }

        // --- our C glue (setjmp-based error handling stays in C) ----------
        m.addIncludePath(b.path("src/c"));
        // (WebAssembly: libjpeg's errors longjmp, through the exception-handling proposal.)
        const sjlj: []const []const u8 = &.{ "-mllvm", "-wasm-enable-sjlj" };
        m.addCSourceFiles(.{ .root = b.path("src/c"), .files = &.{ "jpeg.c", "webp.c" }, .flags = if (arch.isWasm()) common ++ sjlj else common });
        if (arch.isWasm()) m.addAssemblyFile(b.path("src/c/wasm_sjlj.S"));
        return lib;
    }

    /// Adds mozjpeg's SIMD extensions for the target, if there are any we
    /// can build. Returns whether it did.
    fn jpegSimd(b: *std.Build, lib: *std.Build.Step.Compile, target: std.Build.ResolvedTarget, wanted: ?bool) bool {
        const m = lib.root_module;
        const t = target.result;
        if (wanted == false) return false;
        switch (t.cpu.arch) {
            .aarch64 => {
                // Neon intrinsics, compiled by Zig's Clang.
                m.addCMacro("WITH_SIMD", "1");
                m.addCMacro("NEON_INTRINSICS", "1");
                m.addIncludePath(b.path("deps/mozjpeg/simd/arm"));
                m.addCSourceFiles(.{ .root = b.path("deps/mozjpeg/simd/arm"), .files = &mozjpeg_neon_files, .flags = &.{ "-fno-sanitize=undefined", "-Wno-everything" } });
                return true;
            },
            .x86_64 => {
                const format: []const u8 = switch (t.os.tag) {
                    .windows => "win64",
                    .macos, .ios => "macho64",
                    .linux, .freebsd, .netbsd, .openbsd => "elf64",
                    else => return false,
                };
                const nasm = b.findProgram(.{ .names = &.{ "nasm", "yasm" } }) orelse {
                    if (wanted == true) std.debug.panic("-Djpeg-simd=true needs nasm (or yasm) on the PATH", .{});
                    std.log.warn("nasm not found: building mozjpeg without its x86-64 SIMD extensions (JPEG decode/encode ~2-4x slower)", .{});
                    return false;
                };
                const defines: []const []const u8 = switch (t.os.tag) {
                    .windows => &.{ "-DWIN64", "-D__x86_64__" },
                    .macos, .ios => &.{ "-DMACHO", "-D__x86_64__", "-DPIC" },
                    else => &.{ "-DELF", "-D__x86_64__", "-DPIC" },
                };
                for (mozjpeg_x86_64_asm) |file| {
                    const run = b.addSystemCommand(&.{ nasm, "-f", format });
                    run.addArgs(defines);
                    // (NASM wants the trailing separator.)
                    run.addDirectoryArg2(b.path("deps/mozjpeg/simd/nasm"), .{ .prefix = "-I", .suffix = "/" });
                    run.addDirectoryArg2(b.path("deps/mozjpeg/simd/x86_64"), .{ .prefix = "-I", .suffix = "/" });
                    for (mozjpeg_nasm_includes) |inc| run.addFileInput(b.path(b.fmt("deps/mozjpeg/simd/nasm/{s}", .{inc})));
                    const ext = extName(b, file);
                    // jccolor-sse2.asm includes jccolext-sse2.asm and so on.
                    if (ext) |e| run.addFileInput(b.path(b.fmt("deps/mozjpeg/simd/x86_64/{s}", .{e})));
                    const obj = run.addPrefixedOutputFileArg("-o", b.fmt("{s}.o", .{file}));
                    run.addFileArg(b.path(b.fmt("deps/mozjpeg/simd/x86_64/{s}", .{file})));
                    m.addObjectFile(obj);
                }
                m.addCMacro("WITH_SIMD", "1");
                m.addCSourceFiles(.{ .root = b.path("deps/mozjpeg/simd/x86_64"), .files = &.{"jsimd.c"}, .flags = &.{ "-fno-sanitize=undefined", "-Wno-everything" } });
                return true;
            },
            else => return false,
        }
    }

    /// The colour-conversion sources include an `*ext-*` file:
    /// jccolor-sse2.asm -> jccolext-sse2.asm, and so on.
    fn extName(b: *std.Build, file: []const u8) ?[]const u8 {
        const pairs = [_][2][]const u8{ .{ "jccolor-", "jccolext-" }, .{ "jcgray-", "jcgryext-" }, .{ "jdcolor-", "jdcolext-" }, .{ "jdmerge-", "jdmrgext-" } };
        for (pairs) |p| if (std.mem.startsWith(u8, file, p[0])) return b.fmt("{s}{s}", .{ p[1], file[p[0].len..] });
        return null;
    }

    const libdeflate_files = [_][]const u8{
        "lib/crc32.c",            "lib/deflate_compress.c", "lib/deflate_decompress.c",
        "lib/utils.c",            "lib/zlib_compress.c",    "lib/zlib_decompress.c",
        "lib/x86/cpu_features.c", "lib/arm/cpu_features.c",
    };

    const webp_files = [_][]const u8{
        "sharpyuv/sharpyuv.c",               "sharpyuv/sharpyuv_cpu.c",         "sharpyuv/sharpyuv_csp.c",
        "sharpyuv/sharpyuv_dsp.c",           "sharpyuv/sharpyuv_gamma.c",       "sharpyuv/sharpyuv_neon.c",
        "sharpyuv/sharpyuv_sse2.c",          "src/dec/alpha_dec.c",             "src/dec/buffer_dec.c",
        "src/dec/frame_dec.c",               "src/dec/idec_dec.c",              "src/dec/io_dec.c",
        "src/dec/quant_dec.c",               "src/dec/tree_dec.c",              "src/dec/vp8_dec.c",
        "src/dec/vp8l_dec.c",                "src/dec/webp_dec.c",              "src/dsp/alpha_processing.c",
        "src/dsp/alpha_processing_neon.c",   "src/dsp/alpha_processing_sse2.c", "src/dsp/cost.c",
        "src/dsp/cost_neon.c",               "src/dsp/cost_sse2.c",             "src/dsp/cpu.c",
        "src/dsp/dec.c",                     "src/dsp/dec_clip_tables.c",       "src/dsp/dec_neon.c",
        "src/dsp/dec_sse2.c",                "src/dsp/enc.c",                   "src/dsp/enc_neon.c",
        "src/dsp/enc_sse2.c",                "src/dsp/filters.c",               "src/dsp/filters_neon.c",
        "src/dsp/filters_sse2.c",            "src/dsp/lossless.c",              "src/dsp/lossless_enc.c",
        "src/dsp/lossless_enc_neon.c",       "src/dsp/lossless_enc_sse2.c",     "src/dsp/lossless_neon.c",
        "src/dsp/lossless_sse2.c",           "src/dsp/rescaler.c",              "src/dsp/rescaler_neon.c",
        "src/dsp/rescaler_sse2.c",           "src/dsp/ssim.c",                  "src/dsp/ssim_sse2.c",
        "src/dsp/upsampling.c",              "src/dsp/upsampling_neon.c",       "src/dsp/upsampling_sse2.c",
        "src/dsp/yuv.c",                     "src/dsp/yuv_neon.c",              "src/dsp/yuv_sse2.c",
        "src/enc/alpha_enc.c",               "src/enc/analysis_enc.c",          "src/enc/backward_references_cost_enc.c",
        "src/enc/backward_references_enc.c", "src/enc/config_enc.c",            "src/enc/cost_enc.c",
        "src/enc/filter_enc.c",              "src/enc/frame_enc.c",             "src/enc/histogram_enc.c",
        "src/enc/iterator_enc.c",            "src/enc/near_lossless_enc.c",     "src/enc/picture_csp_enc.c",
        "src/enc/picture_enc.c",             "src/enc/picture_psnr_enc.c",      "src/enc/picture_rescale_enc.c",
        "src/enc/picture_tools_enc.c",       "src/enc/predictor_enc.c",         "src/enc/quant_enc.c",
        "src/enc/syntax_enc.c",              "src/enc/token_enc.c",             "src/enc/tree_enc.c",
        "src/enc/vp8l_enc.c",                "src/enc/webp_enc.c",              "src/utils/bit_reader_utils.c",
        "src/utils/bit_writer_utils.c",      "src/utils/color_cache_utils.c",   "src/utils/filters_utils.c",
        "src/utils/huffman_encode_utils.c",  "src/utils/huffman_utils.c",       "src/utils/palette.c",
        "src/utils/quant_levels_dec_utils.c", "src/utils/quant_levels_utils.c", "src/utils/random_utils.c",
        "src/utils/rescaler_utils.c",        "src/utils/thread_utils.c",        "src/utils/utils.c",
    };
    const webp_sse41_files = [_][]const u8{
        "src/dsp/alpha_processing_sse41.c", "src/dsp/dec_sse41.c",      "src/dsp/enc_sse41.c",
        "src/dsp/lossless_enc_sse41.c",     "src/dsp/lossless_sse41.c", "src/dsp/upsampling_sse41.c",
        "src/dsp/yuv_sse41.c",
    };
    const webp_avx2_files = [_][]const u8{ "src/dsp/lossless_avx2.c", "src/dsp/lossless_enc_avx2.c" };

    const mozjpeg_files = [_][]const u8{
        "jaricom.c",  "jcapimin.c", "jcapistd.c", "jccoefct.c", "jccolor.c",  "jcdctmgr.c", "jcext.c",
        "jchuff.c",   "jcicc.c",    "jcinit.c",   "jcmainct.c", "jcmarker.c", "jcmaster.c", "jcomapi.c",
        "jcparam.c",  "jcphuff.c",  "jcprepct.c", "jcsample.c", "jctrans.c",  "jdapimin.c", "jdapistd.c",
        "jdarith.c",  "jdatadst.c", "jdatasrc.c", "jdcoefct.c", "jdcolor.c",  "jddctmgr.c", "jdhuff.c",
        "jdicc.c",    "jdinput.c",  "jdmainct.c", "jdmarker.c", "jdmaster.c", "jdmerge.c",  "jdphuff.c",
        "jdpostct.c", "jdsample.c", "jdtrans.c",  "jerror.c",   "jfdctflt.c", "jfdctfst.c", "jfdctint.c",
        "jidctflt.c", "jidctfst.c", "jidctint.c", "jidctred.c", "jquant1.c",  "jquant2.c",  "jutils.c",
        "jmemmgr.c",  "jmemnobs.c",
    };
    const mozjpeg_neon_files = [_][]const u8{
        "jcgray-neon.c",   "jcphuff-neon.c",  "jcsample-neon.c",       "jdmerge-neon.c", "jdsample-neon.c",
        "jfdctfst-neon.c", "jidctred-neon.c", "jquanti-neon.c",        "jccolor-neon.c", "jidctint-neon.c",
        "jidctfst-neon.c", "jdcolor-neon.c",  "aarch64/jchuff-neon.c", "jfdctint-neon.c", "aarch64/jsimd.c",
    };
    const mozjpeg_x86_64_asm = [_][]const u8{
        "jsimdcpu.asm",      "jfdctflt-sse.asm",  "jccolor-sse2.asm",  "jcgray-sse2.asm",   "jchuff-sse2.asm",
        "jcphuff-sse2.asm",  "jcsample-sse2.asm", "jdcolor-sse2.asm",  "jdmerge-sse2.asm",  "jdsample-sse2.asm",
        "jfdctfst-sse2.asm", "jfdctint-sse2.asm", "jidctflt-sse2.asm", "jidctfst-sse2.asm", "jidctint-sse2.asm",
        "jidctred-sse2.asm", "jquantf-sse2.asm",  "jquanti-sse2.asm",  "jccolor-avx2.asm",  "jcgray-avx2.asm",
        "jcsample-avx2.asm", "jdcolor-avx2.asm",  "jdmerge-avx2.asm",  "jdsample-avx2.asm", "jfdctint-avx2.asm",
        "jidctint-avx2.asm", "jquanti-avx2.asm",
    };
    const mozjpeg_nasm_includes = [_][]const u8{ "jcolsamp.inc", "jdct.inc", "jsimdcfg.inc", "jsimdext.inc" };
};
