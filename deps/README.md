# Vendored C libraries

`zig fetch` cannot download archives in every environment this project is
built in, so the C codecs are vendored here and compiled by `build.zig` with
Zig's C compiler (no CMake, no autotools). Only the files the build needs are
kept: no tests, tools, docs or sample images. Each directory keeps its
upstream license file.

| Library | Version | Upstream commit | License | Used for |
| --- | --- | --- | --- | --- |
| [libdeflate](https://github.com/ebiggers/libdeflate) | v1.27 | `d168ceba9e89e6db03f463dfb0b05e1cf5dd2cf3` | MIT (`libdeflate/COPYING`) | zlib streams of PNG (decode and encode) |
| [mozjpeg](https://github.com/mozilla/mozjpeg) | v4.1.5 | `6c9f0897afa1c2738d7222a0a9ab49e8b536a267` | IJG + BSD-3-Clause + zlib (`mozjpeg/LICENSE.md`, `mozjpeg/README.ijg`) | JPEG decode and encode |
| [libwebp](https://chromium.googlesource.com/webm/libwebp) ([GitHub mirror](https://github.com/webmproject/libwebp)) | v1.6.0 | `4fa21912338357f89e4fd51cf2368325b59e9bd9` | BSD-3-Clause (`libwebp/COPYING`, `libwebp/PATENTS`) | WebP decode, lossy and lossless encode |

## What was taken

- **libdeflate**: `libdeflate.h`, `common_defs.h`, `lib/` (with the x86 and
  ARM CPU-feature code; the library picks its SIMD paths at run time).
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
