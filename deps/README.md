# Vendored C libraries

`zig fetch` cannot download archives in every environment this project is
built in, so the C codecs are vendored here and compiled by `build.zig` with
Zig's C compiler (no CMake, no autotools). Only the files the build needs are
kept: no tests, tools, docs or sample images. Each directory keeps its
upstream license file.

| Library | Version | Upstream commit | License | Used for |
| --- | --- | --- | --- | --- |
| [libdeflate](https://github.com/ebiggers/libdeflate) | v1.27 | `d168ceba9e89e6db03f463dfb0b05e1cf5dd2cf3` | MIT (`libdeflate/COPYING`) | zlib streams of PNG (decode and encode), gzip of `.svgz` |
| [mozjpeg](https://github.com/mozilla/mozjpeg) | v4.1.5 | `6c9f0897afa1c2738d7222a0a9ab49e8b536a267` | IJG + BSD-3-Clause + zlib (`mozjpeg/LICENSE.md`, `mozjpeg/README.ijg`) | JPEG decode and encode |
| [libwebp](https://chromium.googlesource.com/webm/libwebp) ([GitHub mirror](https://github.com/webmproject/libwebp)) | v1.6.0 | `4fa21912338357f89e4fd51cf2368325b59e9bd9` | BSD-3-Clause (`libwebp/COPYING`, `libwebp/PATENTS`) | WebP decode, lossy and lossless encode |
| [libaom](https://aomedia.googlesource.com/aom) ([GitHub mirror](https://github.com/m-ab-s/aom)) | v3.15.3 | `b141d9c45db236335351c8a4b2a14b3ade27c937` | BSD-2-Clause + AOM patent license (`libaom/LICENSE`, `libaom/PATENTS`) | AV1 encode and decode (for AVIF) |
| [libavif](https://github.com/AOMediaCodec/libavif) | v1.4.2 | `c5240fc79fe5c2407e10afd35f5505ef6333ea49` | BSD-2-Clause (`libavif/LICENSE`) | AVIF container, RGB <-> YUV |
| [lunasvg](https://github.com/sammycage/lunasvg) | v3.5.0 (master) | `470e78e2953dcf0d4b46322d64eed6ca84156fec` | MIT (`lunasvg/LICENSE`) | SVG parsing, styling and layout (`fromSvg`) |
| [plutovg](https://github.com/sammycage/plutovg) | v1.3.3 (master) | `557a81886f082cd57532cab0a9880e8393ecf52c` | MIT (`plutovg/LICENSE`); its rasterizer and stroker are FreeType's, under the FTL (`plutovg/source/FTL.TXT`) | 2D rasterization for lunasvg |
| [HarfBuzz](https://github.com/harfbuzz/harfbuzz) | 15.2.0 | `ed51d202cfd0c29372d3ee056eb0dc715688a410` | MIT ("Old MIT", `harfbuzz/COPYING`) | SVG text: shaping, font metrics and glyph outlines |
| [SheenBidi](https://github.com/Tehreer/SheenBidi) | v3.0.0 | `cfe430e7375a7845b679adae9d51dac6deaa8858` | Apache-2.0 (`sheenbidi/LICENSE`) | SVG text: the Unicode bidirectional algorithm |
| [libjxl](https://github.com/libjxl/libjxl) | v0.13.0 | `5a7da83447212fe4900fc29ce97430b881caa67e` | BSD-3-Clause + patent grant (`libjxl/LICENSE`, `libjxl/PATENTS`) | JPEG XL decode (decoder only) |
| [Highway](https://github.com/google/highway) | 1.2.0 | `457c891775a7397bdb0376bb1031e6e027af1c48` | Apache-2.0 or BSD-3-Clause (`highway/LICENSE`, `highway/LICENSE-BSD3`) | SIMD for libjxl |
| [skcms](https://skia.googlesource.com/skcms) | (libjxl's submodule) | `96d9171c94b937a1b5f0293de7309ac16311b722` | BSD-3-Clause (`skcms/LICENSE`) | colour management for libjxl (ICC -> sRGB) |

## What was taken

- **libdeflate**: `libdeflate.h`, `common_defs.h`, `lib/` (with the x86 and
  ARM CPU-feature code; the library picks its SIMD paths at run time). One
  local addition, marked `napi-zig-image`, off by default:
  `libdeflate_nzi_set_sparse_insertion()`, with which the lazy compressors
  index only the last positions of a long match (`hc_matchfinder.h`,
  `deflate_compress.c`). The PNG encoder turns it on: a mostly transparent
  image compresses 2-3x faster, to about the same size. oxipng leaves it
  off, so its output stays libdeflate's (and upstream's).
- **mozjpeg**: the `libjpeg` library sources and headers of the top-level
  directory (not the tools, TurboJPEG, the Java bindings or `jcarith.c`, as
  arithmetic *encoding* is off), and from `simd/`: `nasm/` and `x86_64/`
  (NASM sources, built when `nasm` is on the `PATH`; selected at run time:
  SSE2 or AVX2), `arm/` and `arm/aarch64/` (Neon intrinsics, always built on
  AArch64). `config/` holds hand-written replacements for the headers CMake
  generates (`jconfig.h`, `jconfigint.h`, `jversion.h`,
  `simd/arm/neon-compat.h`); they work for every target because they use
  Clang's predefined macros.
- **libwebp**: `src/{dec,dsp,enc,utils,webp}` and `sharpyuv/`, without the
  MIPS / MSA files, the mux/demux libraries and the build files. The SSE4.1
  and AVX2 files are compiled with `-msse4.1` / `-mavx2` and
  `WEBP_HAVE_SSE41` / `WEBP_HAVE_AVX2`, as libwebp's CMake build does, so
  they are selected at run time on a baseline x86-64 build.

- **libaom**: the sources and headers of the `aom`, `aom_dsp`, `aom_mem`,
  `aom_ports`, `aom_scale`, `aom_util`, `av1` (encoder and decoder), `common` and
  `third_party` (`fastfeat`, `vector`, `x86inc`) trees that a
  CMake build of the static library actually compiles (taken from its
  dependency files), plus their license files. No tests, tools, examples,
  docs or the libwebm / libyuv / googletest third-party trees.
  `config/` and `arch/*/config/` replace the CMake-generated headers:
  `aom_config.h` derives the architecture from Clang's predefined macros
  (so one copy serves every target; `NZI_AOM_NO_SIMD` forces the C code),
  `aom_config.asm` is for x86-64 NASM, and the run-time CPU dispatch tables
  (`aom_dsp_rtcd.h`, `aom_scale_rtcd.h`, `av1_rtcd.h`) are generated by
  libaom's `rtcd.pl` for x86-64 (SSE2 ... AVX2; AVX-512 off), AArch64
  (Neon, CRC32, DotProd, I8MM; SVE off) and generic C. The file lists of
  `build/aom_files.zig` come from the same CMake builds. High bit depth is
  on (10/12-bit AVIF decode). On WASI, `aom_config.h` turns `CONFIG_MULTITHREAD`
  off (marked `napi-zig-image`): wasi-libc has no `pthread_create`.
- **libavif**: `src/` (the AOM codec glue only), `include/avif/`, and the
  small libyuv subset libavif ships in `third_party/libyuv` (scaling).
  `build/avif.zig` builds it with `AVIF_CODEC_AOM` and without libyuv /
  libsharpyuv, as upstream's `libavif-sys` does.
- **lunasvg**: `include/` and `source/`. Local changes, marked
  `napi-zig-image`: `Document::fillBoundingBox()` (the content's bounding
  box without strokes, which usvg uses for the size of a percentage-sized
  root without a `viewBox`), and `Document::loadFromFile()` returns null on
  WASI (its libc++ has no file streams; nothing calls it). Text:
  `svgtextelement.{h,cpp}` is rewritten to collect usvg's text chunks and
  spans (positions, rotation, fonts, decorations, baseline shifts,
  `textPath`, ...) and to draw the outlines that `src/c/svg_textlayout.cpp`
  returns, instead of lunasvg's own layout; the `textPath` element, the
  text properties lunasvg did not know (`font-stretch`, `font-variant`,
  `font-kerning`, `font-variation-settings`, `font-optical-sizing`,
  `text-decoration`, `paint-order`, `kerning`, `startOffset`), the CSS
  `font` shorthand, usvg's named font sizes (`small`, `larger`, ...) and a
  `Path` constructor that adopts a plutovg path are added. Filters:
  `svgfilterelement.{h,cpp}` (usvg's filter resolution: regions,
  `primitiveUnits`, inputs, `color-interpolation-filters`, the CSS filter
  functions) and `svgfilterengine.cpp` (resvg's rendering of every `fe*`
  primitive on premultiplied plutovg surfaces, in a layer with the
  rotation removed, as resvg does; the box and IIR blurs, the colour-space
  conversion and the compositing are vectorized or reordered to read
  memory in order, with resvg's arithmetic unchanged) are new; `mix-blend-mode`, `isolation`,
  `image-rendering`, `transform-origin`, `context-fill` / `context-stroke`
  and usvg's ellipse radii rules are added; `<image>` and `feImage` also
  load WebP (libwebp) and SVG (a nested document, normalized by
  `src/svg.zig` as the main one); the bounding boxes are tight (curve
  extrema, as tiny-skia computes them), and masks and clip paths cover the
  whole layer, which a filter region can make larger than the element.
  `Canvas::convertToLuminanceMask` skips the divisions of transparent and
  opaque pixels (the same values).
  lunasvg and plutovg are compiled with `-ffp-contract=off`: Rust never
  fuses a multiply and an add, and a fused one moves filter regions by a
  pixel.
- **HarfBuzz**: `src/hb-nzi.cc`, its amalgamation (`harfbuzz.cc`) without
  the platform and library backends (CoreText, DirectWrite, FreeType, GLib,
  Graphite, GDI, Uniscribe, WebAssembly), and the files of `src/` it
  includes (taken from the compiler's dependency files).
  `hb-nzi-config.h` (passed as `HB_CONFIG_OVERRIDE_H`) compiles out what SVG
  text does not use: colour fonts, bitmaps, hinting, vertical metrics,
  names, the buffer serializer, the fallback shaper. It keeps OpenType and
  AAT shaping, CFF/CFF2 and TrueType outlines (`hb_font_draw_glyph`) and
  variable fonts. Built with `-Os` and hidden visibility: about 0.9 MB of
  the addon.
- **SheenBidi**: `Headers/` and `Source/`, compiled as one unit
  (`SB_CONFIG_UNITY`).
- **plutovg**: `include/` and `source/` (with its bundled stb_truetype /
  stb_image). Local changes, marked `napi-zig-image`: gradient stops are
  interpolated as straight (non-premultiplied) colors, as SVG and resvg do
  (`plutovg-blend.c`; upstream plutovg interpolates premultiplied colors,
  which darkens gradients between stops of different opacity), and
  ellipses and rounded rectangles start at the point SVG says
  (`plutovg-path.c`), so that dash patterns line up with resvg's, the
  separable and non-separable blend modes are added as operators, and
  textures can be sampled bilinearly or bicubically as tiny-skia does
  (`PLUTOVG_TEXTURE_TYPE_PLAIN_BILINEAR` / `_BICUBIC`, used for images and
  filter layers), and the
  font and glyph caches are locked with a pthread mutex on POSIX
  (`plutovg-font.c`; upstream only locks on Windows or with C11
  `threads.h`). (Its font code is no longer used: SVG text goes through
  HarfBuzz.) Speed, with the same pixels: FreeType's rasterizer
  (`plutovg-ft-raster.c`) keeps the cells of a band in a dense array with
  a bitmap of the cells in use, instead of sorted linked lists in an 8 KB
  pool (finding a cell walked its row, and a full pool split the band and
  decomposed the whole outline again: a line of text, one wide path, took
  several milliseconds); without the pool it no longer needs
  `setjmp`/`longjmp`. A band holds up to 64K cells (area and cover side
  by side), and its buffer is kept in the span buffer for the next path
  of the canvas (`plutovg_span_buffer_t.raster_work`, freed with it);
  the outline conversion rounds coordinates inline instead of calling
  `roundf` (`plutovg-rasterize.c`, the same values). Source-over of a
  solid color or of a gradient / texture row is done 8 pixels at a time
  with vector types, the pad mode of linear gradients has its own loop,
  and the clamp of filtered image sampling is computed once per paint
  instead of per tap (`plutovg-blend.c`).

- **libjxl**: the public headers (`lib/include/jxl`), the 76 sources of
  the decoder (`JPEGXL_INTERNAL_DEC_SOURCES` plus `cms/jxl_cms.cc`) and the
  internal headers they include (taken from the compiler's dependency
  files). Built without JPEG reconstruction and without metadata boxes
  (`JPEGXL_ENABLE_TRANSCODE_JPEG=0`, `JPEGXL_ENABLE_BOXES=0`), so brotli is
  not needed. `config/jxl/` replaces the CMake-generated `jxl_export.h`,
  `jxl_cms_export.h` and `version.h`.
- **Highway**: `hwy/` headers (without the PPC, RISC-V and 256-bit WASM ops
  and the tests; `wasm_128-inl.h` is there for the WebAssembly build) and the five runtime sources libjxl links (`abort`, `targets`,
  `per_target`, `print`, `aligned_allocator`). On x86-64, libjxl's SIMD
  code is compiled for SSE2, SSE4 and AVX2 and picked at run time
  (AVX-512 and SSSE3 off, to keep the size down); on AArch64 the static
  NEON target only.
- **skcms**: `skcms.cc`, `skcms.h`, `src/` with the baseline transform only
  (`SKCMS_DISABLE_HSW` / `SKCMS_DISABLE_SKX`): libjxl only uses it to
  build transforms to sRGB, not on its hot path.

## Why libjxl for JPEG XL (and not J40 or a port of jxl-rs)

Upstream decodes with jxl-rs (Rust) and moxcms. A Zig addon can link C or
C++ only. libjxl is the reference decoder and the only complete one in C or
C++ (J40 is a single-file C decoder that does not cover the whole format
and is no longer maintained), so it decodes every file jxl-rs does and its
CMS output matches djxl's. It is big - with libc++ and the HEIC glue it
adds 1.1 MB to the addon on AArch64 and 1.6 MB on x86-64 (three SIMD
levels) - but it is the only option that keeps the format's full coverage
and cross-compiles with Zig's clang for all eight targets. Upstream's PQ / HLG tone mapping (`jxl_hdr.rs`) is ported to Zig
on top of it (`src/jxl_hdr.zig`).

## Why libaom for AVIF decoding too (and no dav1d)

Upstream's `libavif` crate is built with `codec-aom`, so libaom encodes and
decodes. dav1d decodes faster, but AV1 decoding is bit-exact (both give the
same pixels), and dav1d would add a second large codec (its x86 assembly is
over a megabyte of object code per bit depth, plus a meson-only build to
port) while libaom's decoder shares most of its code (DSP, transforms,
entropy coding) with the encoder that has to be there anyway. Decode is a
small part of AVIF work (encoding a 1 MP image takes ~50x longer than
decoding it), so binary size wins.

## Why libdeflate (and no libpng / zlib)

The PNG codec (`src/png.zig`) is written in Zig and needs whole-buffer
deflate only: a PNG's decompressed size is known from its header, and the
encoder compresses the filtered image in one call. libdeflate is the fastest
widely used deflate implementation for that case (roughly 2-3x zlib's
inflate and faster than zlib-ng's, with SIMD Adler-32 and CRC-32 chosen at
run time), it is small and dependency-free, and oxipng - which upstream's
`losslessCompressPng` uses - is built on it too, so the later port of that
optimizer can reuse it. libpng would have needed a streaming zlib (zlib or
zlib-ng in compat mode) in addition.

## Updating

Clone the new tag, copy the same files over (see the lists in `build.zig`),
update the commits above, and diff `config/` against the `.in` templates of
the new mozjpeg version.
