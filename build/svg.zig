//! Builds lunasvg (C++17) and plutovg (C11), the SVG renderer behind
//! `Transformer.fromSvg`, as a static library with Zig's C/C++ compiler.
//! Used by `build.zig`. No exceptions and no RTTI (lunasvg uses neither),
//! which keeps the libc++ that gets linked in small.

const std = @import("std");

// No fused multiply-add contraction: resvg (Rust) never fuses, and a fused
// `x * w + bx` can put a filter region edge a pixel off.
const common: []const []const u8 = &.{ "-fno-sanitize=undefined", "-Wno-everything", "-ffp-contract=off" };

pub fn addLibrary(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "svg",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
            .pic = true,
        }),
    });
    const m = lib.root_module;
    m.addCMacro("PLUTOVG_BUILD_STATIC", "1");
    m.addCMacro("LUNASVG_BUILD_STATIC", "1");
    // WebAssembly (WASI) has no system fonts, and no mmap to read them with:
    // text is not drawn there (as upstream's wasm build, whose fontdb finds none).
    if (target.result.os.tag == .wasi) m.addCMacro("PLUTOVG_DISABLE_FONT_FACE_CACHE_LOAD", "1");
    m.addIncludePath(b.path("deps/plutovg/include"));
    m.addIncludePath(b.path("deps/lunasvg/include"));
    m.addIncludePath(b.path("deps/lunasvg/source"));
    m.addIncludePath(b.path("src/c"));
    m.addIncludePath(b.path("deps/harfbuzz/src"));
    m.addIncludePath(b.path("deps/sheenbidi/Headers"));
    // (WebAssembly: FreeType's rasterizer uses setjmp/longjmp, through the
    // exception-handling proposal.)
    const c_flags = common ++ &[_][]const u8{ "-std=gnu11", "-fvisibility=hidden" };
    m.addCSourceFiles(.{ .root = b.path("deps/plutovg/source"), .files = &plutovg_files, .flags = if (target.result.cpu.arch.isWasm()) c_flags ++ &[_][]const u8{ "-mllvm", "-wasm-enable-sjlj" } else c_flags });
    const cxx = common ++ &[_][]const u8{ "-std=c++17", "-fno-exceptions", "-fno-rtti" };
    // (Hidden visibility: nothing outside the addon calls lunasvg, plutovg or
    // the text code, so the linker drops what is not used, such as
    // plutovg's own font code.)
    const hidden = &[_][]const u8{ "-fvisibility=hidden", "-fvisibility-inlines-hidden" };
    m.addCSourceFiles(.{ .root = b.path("deps/lunasvg/source"), .files = &lunasvg_files, .flags = cxx ++ hidden });
    // Text: the font database, the layout (src/c/svg_textlayout.cpp), and
    // HarfBuzz for shaping and glyph outlines, built as one unit with the
    // features SVG text uses (deps/harfbuzz/hb-nzi-config.h), and SheenBidi
    // for bidirectional text.
    m.addCSourceFiles(.{ .root = b.path("src/c"), .files = &.{"svg.cpp"}, .flags = cxx });
    m.addCSourceFiles(.{ .root = b.path("src/c"), .files = &.{ "svg_fontdb.cpp", "svg_textlayout.cpp" }, .flags = cxx ++ hidden });
    m.addCSourceFiles(.{
        .root = b.path("deps/harfbuzz"),
        .files = &.{"src/hb-nzi.cc"},
        .flags = cxx ++ hidden ++ &[_][]const u8{ "-DNDEBUG", "-DHB_CONFIG_OVERRIDE_H=\"hb-nzi-config.h\"", "-fno-threadsafe-statics", "-Os" },
    });
    m.addIncludePath(b.path("deps/harfbuzz"));
    m.addCSourceFiles(.{
        .root = b.path("deps/sheenbidi/Source"),
        .files = &.{"SheenBidi.c"},
        .flags = common ++ &[_][]const u8{ "-std=gnu11", "-DNDEBUG", "-DSB_CONFIG_UNITY", "-fvisibility=hidden" },
    });
    m.addIncludePath(b.path("deps/sheenbidi/Source"));
    // svgz: libdeflate's gzip wrapper (its deflate core is in the codecs library).
    m.addIncludePath(b.path("deps/libdeflate"));
    m.addCSourceFiles(.{ .root = b.path("deps/libdeflate/lib"), .files = &.{"gzip_decompress.c"}, .flags = common });
    return lib;
}

const plutovg_files = [_][]const u8{
    "plutovg-blend.c",     "plutovg-canvas.c",  "plutovg-font.c",  "plutovg-ft-math.c", "plutovg-ft-raster.c",
    "plutovg-ft-stroker.c", "plutovg-matrix.c", "plutovg-paint.c", "plutovg-path.c",    "plutovg-rasterize.c",
    "plutovg-surface.c",
};

const lunasvg_files = [_][]const u8{
    "graphics.cpp",          "lunasvg.cpp",       "svgelement.cpp",     "svggeometryelement.cpp", "svglayoutstate.cpp",
    "svgpaintelement.cpp",   "svgparser.cpp",     "svgproperty.cpp",    "svgrenderstate.cpp",     "svgtextelement.cpp",
    "svgfilterelement.cpp",  "svgfilterengine.cpp",
};
