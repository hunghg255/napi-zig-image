//! Builds libavif with libaom (AV1 encoder and decoder) as a static
//! library, with Zig's C compiler: no CMake. Used by `build.zig`.
//!
//! libaom's SIMD is chosen at run time (its RTCD tables): on x86-64 the
//! SSE2 ... AVX2 sources are compiled with their own target features and the
//! NASM sources are assembled when `nasm` is on the PATH; on AArch64 the
//! Neon sources are always built, and the DotProd / I8MM / CRC32 ones with
//! those features enabled per file. Any other architecture gets the C code.

const std = @import("std");
const files = @import("aom_files.zig");

const native_flags: []const []const u8 = &.{ "-fno-sanitize=undefined", "-Wno-everything", "-std=gnu11" };
// WebAssembly: libaom's error handling is setjmp/longjmp, through the
// exception-handling proposal.
const wasm_flags: []const []const u8 = native_flags ++ &[_][]const u8{ "-mllvm", "-wasm-enable-sjlj" };

pub fn addLibrary(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, nasm_wanted: ?bool) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "avif",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .pic = true,
        }),
    });
    const m = lib.root_module;
    const t = target.result;
    const common_flags = if (t.cpu.arch.isWasm()) wasm_flags else native_flags;

    // --- libaom ---------------------------------------------------------
    // x86-64's RTCD tables reference the NASM functions: without nasm,
    // libaom is built with its C code only.
    const nasm: ?[]const u8 = if (t.cpu.arch != .x86_64 or nasm_wanted == false) null else b.findProgram(.{ .names = &.{"nasm"} }) orelse blk: {
        if (nasm_wanted == true) std.debug.panic("-Djpeg-simd=true needs nasm on the PATH", .{});
        std.log.warn("nasm not found: building libaom without its x86-64 SIMD (AVIF encode/decode several times slower)", .{});
        break :blk null;
    };
    const arch_dir: []const u8 = switch (t.cpu.arch) {
        .x86_64 => if (nasm != null) "x86_64" else "generic",
        .aarch64 => "arm64",
        else => "generic",
    };
    if (std.mem.eql(u8, arch_dir, "generic")) m.addCMacro("NZI_AOM_NO_SIMD", "1");
    m.addIncludePath(b.path("deps/libaom"));
    m.addIncludePath(b.path(b.fmt("deps/libaom/arch/{s}", .{arch_dir})));
    if (t.os.tag == .windows) m.addCMacro("_WIN32_WINNT", "0x0601");
    const root = b.path("deps/libaom");
    m.addCSourceFiles(.{ .root = root, .files = &files.aom_c, .flags = common_flags });
    switch (t.cpu.arch) {
        .x86_64 => if (nasm) |nasm_path| {
            // (Target features rather than `-m` flags: Zig passes the target
            // CPU's feature set explicitly, which `-mavx2` does not override
            // when cross-compiling for a baseline CPU.)
            const groups = [_]struct { []const []const u8, []const []const u8 }{
                .{ &files.aom_sse2, &.{"+sse2"} },
                .{ &files.aom_sse3, &.{ "+sse2", "+sse3" } },
                .{ &files.aom_ssse3, &.{ "+sse2", "+sse3", "+ssse3" } },
                .{ &files.aom_sse4_1, &.{ "+sse2", "+sse3", "+ssse3", "+sse4.1" } },
                .{ &files.aom_sse4_2, &.{ "+sse2", "+sse3", "+ssse3", "+sse4.1", "+sse4.2", "+crc32", "+popcnt" } },
                .{ &files.aom_avx, &.{ "+sse2", "+sse3", "+ssse3", "+sse4.1", "+sse4.2", "+popcnt", "+avx" } },
                .{ &files.aom_avx2, &.{ "+sse2", "+sse3", "+ssse3", "+sse4.1", "+sse4.2", "+popcnt", "+avx", "+avx2" } },
            };
            for (groups) |g| {
                var flags: std.ArrayList([]const u8) = .empty;
                flags.appendSlice(b.allocator, common_flags) catch @panic("OOM");
                for (g[1]) |f| flags.appendSlice(b.allocator, &.{ "-Xclang", "-target-feature", "-Xclang", f }) catch @panic("OOM");
                m.addCSourceFiles(.{ .root = root, .files = g[0], .flags = flags.items });
            }
            addAomAsm(b, lib, target, nasm_path);
        },
        .aarch64 => {
            const groups = [_]struct { []const []const u8, []const []const u8 }{
                .{ &files.aom_neon, &.{} },
                .{ &files.aom_arm_crc32, &.{ "-Xclang", "-target-feature", "-Xclang", "+crc" } },
                .{ &files.aom_neon_dotprod, &.{ "-Xclang", "-target-feature", "-Xclang", "+dotprod" } },
                .{ &files.aom_neon_i8mm, &.{ "-Xclang", "-target-feature", "-Xclang", "+dotprod", "-Xclang", "-target-feature", "-Xclang", "+i8mm" } },
            };
            for (groups) |g| {
                var flags: std.ArrayList([]const u8) = .empty;
                flags.appendSlice(b.allocator, common_flags) catch @panic("OOM");
                flags.appendSlice(b.allocator, g[1]) catch @panic("OOM");
                m.addCSourceFiles(.{ .root = root, .files = g[0], .flags = flags.items });
            }
        },
        else => {},
    }

    // --- libavif --------------------------------------------------------
    m.addIncludePath(b.path("deps/libavif/include"));
    // (libavif's built-in subset of libyuv, for scaling only: the RGB <-> YUV
    // conversion is libavif's own, as upstream builds it with AVIF_LIBYUV=OFF.)
    m.addIncludePath(b.path("deps/libavif/third_party/libyuv/include"));
    m.addCMacro("AVIF_CODEC_AOM", "1");
    m.addCMacro("AVIF_CODEC_AOM_ENCODE", "1");
    m.addCMacro("AVIF_CODEC_AOM_DECODE", "1");
    m.addCSourceFiles(.{ .root = b.path("deps/libavif/src"), .files = &libavif_files, .flags = common_flags });
    m.addCSourceFiles(.{ .root = b.path("deps/libavif/third_party/libyuv/source"), .files = &.{ "scale.c", "scale_common.c", "scale_any.c", "row_common.c", "planar_functions.c" }, .flags = common_flags });
    m.addCSourceFiles(.{ .root = b.path("src/c"), .files = &.{"avif.c"}, .flags = common_flags });
    return lib;
}

/// The x86-64 NASM sources (SAD, variance, sub-pixel filters, quantizers,
/// transforms).
fn addAomAsm(b: *std.Build, lib: *std.Build.Step.Compile, target: std.Build.ResolvedTarget, nasm: []const u8) void {
    const m = lib.root_module;
    const t = target.result;
    const format: []const u8 = switch (t.os.tag) {
        .windows => "win64",
        .macos, .ios => "macho64",
        else => "elf64",
    };
    for (files.aom_x86_64_asm) |file| {
        const run = b.addSystemCommand(&.{ nasm, "-f", format });
        run.addDirectoryArg2(b.path("deps/libaom"), .{ .prefix = "-I", .suffix = "/" });
        for (asm_includes) |inc| run.addFileInput(b.path(b.fmt("deps/libaom/{s}", .{inc})));
        const obj = run.addPrefixedOutputFileArg("-o", b.fmt("{s}.o", .{std.fs.path.stem(file)}));
        run.addFileArg(b.path(b.fmt("deps/libaom/{s}", .{file})));
        m.addObjectFile(obj);
    }
}

const asm_includes = [_][]const u8{ "third_party/x86inc/x86inc.asm", "aom_ports/x86_abi_support.asm", "config/aom_config.asm" };

const libavif_files = [_][]const u8{
    "alpha.c",       "avif.c",         "codec_aom.c",             "colr.c",              "colrconvert.c",
    "diag.c",        "exif.c",         "gainmap.c",               "io.c",                "mem.c",
    "obu.c",         "properties.c",   "rawdata.c",               "read.c",              "reformat.c",
    "reformat_libsharpyuv.c", "reformat_libyuv.c", "sampletransform.c", "scale.c", "stream.c",
    "utils.c",       "write.c",
};
