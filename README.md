# napi-zig-image

A port of [`@napi-rs/image`](https://github.com/Brooooooklyn/Image) to Zig,
built as a Node.js addon with [napi-zig](https://www.npmjs.com/package/@hunghg255/napi-zig-cli).
The JavaScript API is the one in `@napi-rs/image@1.16.0`'s `index.d.ts`: the
same class and function names, signatures, enums, defaults and error messages.
Features that are not ported yet still exist, but they throw (or reject with)
`"<feature> is not implemented yet in napi-zig-image"`. They are listed in the
[TODO](#todo) below.

**Documentation: <https://hunghg255.github.io/napi-zig-image/>** (English and
Vietnamese), with a [live demo](https://hunghg255.github.io/napi-zig-image/demo)
that runs the WebAssembly build in your browser: resize, filter and encode an
image to WebP, AVIF, JPEG or PNG, optimize PNGs, render SVGs. The site's
sources are in [`website/`](./website).

```js
import { Transformer, ResizeFilterType } from '@hunghg255/napi-zig-image'

const webp = await new Transformer(input)
  .rotate()                       // apply the EXIF orientation
  .resize(450, null, ResizeFilterType.Lanczos3)
  .webp(75)
```

Status: **phase 3** (phase 1: PNG, JPEG, WebP and every pixel operation;
phase 2: AVIF and the image-rs formats; phase 3: SVG).

## What is implemented

| Area | Status |
| --- | --- |
| Decode PNG (all color types and bit depths, interlaced, `tRNS`) | Zig codec (`src/png.zig`) + libdeflate |
| Decode JPEG | mozjpeg (libjpeg API, NASM / Neon SIMD) |
| Decode WebP (lossy, lossless, alpha) | libwebp |
| EXIF parsing (`metadata(true)`, `orientation`, `rotate()`) | Zig port of rexif's tag table (`src/exif.zig`) |
| Encode PNG (`png({ compressionType, filterType })`) | Zig codec + libdeflate |
| Encode JPEG (`jpeg(quality)`) | mozjpeg |
| Encode WebP (`webp(quality)`, `webpLossless()`) | libwebp |
| Encode and decode AVIF (`avif(AvifConfig)`) | libavif + libaom (encoder and decoder) |
| Decode JPEG XL (first frame, upright, converted to sRGB; PQ / HLG tone mapped as upstream's `jxl_hdr.rs`) | libjxl 0.13 decoder + skcms; HDR tone mapping ported to Zig (`src/jxl_hdr.zig`) |
| Encode and decode HEIC (`heic(HeicConfig)`), macOS and Windows only | the OS codec: ImageIO / CoreGraphics on macOS, WIC on Windows (`src/heic*.zig`); other platforms fail with upstream's message |
| Decode TIFF (strips, tiles, planar; none / LZW / PackBits / Deflate / JPEG / CCITT Group 4; predictors; gray 1/8/16, RGB(A) 8/16/32F, CMYK) | Zig port of the `tiff` crate (`src/formats/tiff.zig`); JPEG strips and tiles through mozjpeg, Group 4 through a Zig port of the fax crate (`src/formats/fax.zig`) |
| Decode BMP (1-32 bits, bitfields, RLE4/8), ICO (PNG and BMP entries), PNM (P1-P7), DDS (DXT1/3/5), Radiance HDR | Zig ports of image-rs' codecs (`src/formats/`) |
| Encode BMP, ICO, TIFF, PNM (PAM), TGA (`bmp()`, `ico()`, `tiff()`, `pnm()`, `tga()`) | Zig, byte-identical to upstream |
| `Transformer.fromSvg(input, background)` (SVG and svgz) | lunasvg + plutovg, behind a Zig port of usvg's parsing and size rules (see [SVG](#svg)) |
| `rawPixels()`, `Transformer.fromRgbaPixels()` | yes |
| `metadata()`, `rotate()`, `grayscale()`, `invert()`, `adjustContrast()`, `brighten()`, `huerotate()`, `opacity()`, `crop()` | yes, in Zig with `@Vector` |
| `resize()` (image-rs filters, `ResizeFit`) | yes, byte-identical to upstream |
| `fastResize()` (fast_image_resize algorithms, `ResizeFit`) | yes, byte-identical to upstream |
| `blur()`, `unsharpen()`, `filter3x3()` | yes |
| `overlay()`, `composite()` (25 blend modes, gravity, tiling) | yes |
| `losslessCompressPng()`, `compressJpeg()`, `pngQuantize()` | oxipng port (`src/oxipng.zig`), mozjpeg, upstream's quantizer port (`src/quantize.zig`) |
| Async (`Promise`) and `*Sync` variants, `AbortSignal` | yes |
| Prebuilt targets | linux x64/arm64 (gnu, musl), darwin x64/arm64, win32 x64/arm64, and WebAssembly (`wasm32-wasi-threads`: Node.js, Bun, Deno, browsers; see [WebAssembly](#webassembly)) |

## TODO

Each of these exists in the API and throws or rejects with a clear
"not implemented yet" error.

Nothing at the moment: every feature of the API is ported.


## Differences from @napi-rs/image

- **JPEG encoding** uses mozjpeg (`JCP_FASTEST` profile, optimised Huffman
  tables, 4:2:0) instead of image-rs' baseline encoder. The files are about
  20% smaller at the same quality and are not byte-identical.
- **JPEG decoding** uses libjpeg's IDCT and upsampling instead of
  zune-jpeg's. Pixels can differ by a few levels, so the JPEG tests compare
  against `@napi-rs/image` with a tolerance instead of using snapshots.
- **`compressJpeg()` with a quality below 100** re-encodes with mozjpeg's
  maximum-compression profile instead of image-rs' baseline encoder (about
  36% smaller at quality 75). Its lossless path, `losslessCompressPng()` and
  `pngQuantize()` match upstream byte for byte. A truncated input can fail
  with a different message.
- PNG and WebP outputs, and every pixel operation on PNG input, match
  upstream byte for byte (`unsharpen` within 1 level). Upstream quirks are
  replicated on purpose: fast_image_resize's double alpha premultiply, and
  `ResizeFit.Cover` cropping right/bottom.
- **AVIF** is encoded and decoded with libaom 3.15 and libavif 1.4 (upstream:
  libaom 3.11 for encoding, dav1d for decoding, libavif 1.0). Decoding is
  bit-exact (both are conforming AV1 decoders); encoded files differ by a
  few bytes.
- **PNG encoding** with `CompressionType.Fast`, and the PNG inside an
  ICO, is compressed as upstream's png crate does it, with a port of
  fdeflate (`src/fdeflate.zig`), so those files are byte-identical. The
  `Default` and `Best` levels use libdeflate (upstream: miniz_oxide), so
  their bytes differ slightly.
- **Formats upstream does not decode** (GIF, OpenEXR, Farbfeld, QOI, and
  TGA, which image-rs never detects) fail with upstream's message, and
  `farbfeld()` fails as upstream's does.
- **TIFF with JPEG compression** is decoded with mozjpeg (upstream:
  zune-jpeg), so the pixels can differ by a level or so. As upstream, only
  "new-style" JPEG (compression 7, with or without `JPEGTables`) is read,
  without color conversion: RGB and gray files decode, YCbCr ones (libtiff's
  default) fail with upstream's `Unknown(24)` color type error, and
  old-style JPEG (6) fails as an unsupported compression. CCITT Group 4 is
  bit-exact; Modified Huffman (2) and Group 3 (3) fail as upstream's do, and
  FillOrder is ignored as upstream ignores it.
- **JPEG XL** is decoded with libjxl and skcms (upstream: jxl-rs and
  moxcms). Lossless sRGB, PQ / HLG (non-XYB) and orientation fixtures match
  upstream exactly; wide-gamut and lossy files are within 1 level. Upstream's
  tone mapping is ported, but XYB-coded HDR files go through a different
  inverse XYB / colour pipeline, so they can differ by much more (up to
  ~5000 of 65535 on saturated PQ colours); against libjxl's own `djxl` this
  port is the closer one. The error messages after the
  "Decode jxl image failed: " prefix are libjxl's, not jxl-rs'. A decode
  runs on a pool of up to 8 threads (one decode at a time; the others run
  on their own thread, as upstream's always does); the pixels do not depend
  on the thread count.
- **HEIC** goes through the same OS APIs as upstream; the frameworks / COM
  interfaces are loaded at run time (dlopen on macOS, vtables on Windows),
  so cross-compiling needs no SDK.
- **PNG decoding** does not check chunk CRCs (the png crate rejects a
  critical chunk with a bad CRC).
- **SVG** is rendered by a different renderer; see [SVG](#svg).
- **SIMD**: the portable x86-64 binaries carry the hot Zig kernels
  (`fastResize`, `resize`, the PNG filters, `pngQuantize`, `blur`) three
  times, for baseline x86-64, x86-64-v3 (AVX2) and x86-64-v4 (AVX-512), and
  pick one at run time (`src/simd.zig`); every level gives the same bytes.
  `NZI_SIMD=baseline` or `NZI_SIMD=x86-64-v3` caps the level.
- **Memory** (Linux): up to 8 freed blocks of 256 KB or more (32 MB at
  most) are kept for the next calls instead of going back to `free`, so
  image-sized buffers are not faulted in again on every call; malloc's
  process-wide settings are untouched. Re-measured with this (median per
  call, one at a time, `bench/README.md`): encode TIFF 1.75 → 0.96 ms
  (upstream 1.26), encode BMP 2.10 → 1.30 ms (upstream 1.96), decode PNG
  6.59 → 4.81 ms (upstream 5.76).
- **AVIF** tunes libaom for SSIM, as upstream's libavif 1.0 does (libavif
  1.4 would pick libaom's newer "iq" tune), so file sizes and encode times
  are close to upstream's; the bytes are not identical (libaom 3.15 here,
  3.11 upstream).
- The binary is about 9-13 MB per target (upstream: about 22 MB); libaom (AV1
  encoder and decoder with its SIMD) is about 5.5-7.8 MB of it, libjxl
  (with libc++) 1.1-1.6 MB, and SVG (lunasvg, plutovg, the Zig front end)
  about 0.8-1.1 MB, plus about 1 MB for SVG text (HarfBuzz, SheenBidi and
  the text layout).

## SVG

`Transformer.fromSvg()` does what upstream's does: the same accepted
inputs (string, `Uint8Array` / `Buffer`, gzip-compressed svgz), the same
raster size (the SVG's size, scaled by the smallest power of two that makes
it at least 1000 px wide or tall, with the same size guard), the same
background parsing (svgtypes), straight (demultiplied) RGBA, format
`"svg"`, and the same error messages. Upstream uses resvg; porting resvg,
usvg, tiny-skia and their text stack (fontdb, harfrust, skrifa) to Zig is
some 60k lines of Rust, so this port splits the work:

- **In Zig** (`src/svg/`): everything that decides *whether* and *at which
  size* an SVG renders, and the errors: a port of roxmltree (XML
  well-formedness, entities, namespaces, its error messages), usvg's root
  checks, size resolution (units, percentages, `viewBox`, content bounding
  box) and element filtering (`switch`, conditional attributes, `a`,
  unknown and foreign elements, `href` precedence, `<style>` sheets), the
  whitespace handling of text (`xml:space`) and `tref`, and a port of
  svgtypes' color parser for `background`. The document is then written
  back in a normalized form.
- **In C/C++** (`deps/lunasvg`, `deps/plutovg`): rendering of that
  normalized document with [lunasvg](https://github.com/sammycage/lunasvg)
  (about 9k lines) and [plutovg](https://github.com/sammycage/plutovg),
  with a few small changes so it matches resvg more often (see
  `deps/README.md`).
- **Text** (`src/c/svg_textlayout.cpp`, `src/c/svg_fontdb.cpp`): a C++ port
  of usvg's text layout and of fontdb, on
  [HarfBuzz](https://github.com/harfbuzz/harfbuzz) (shaping, metrics,
  glyph outlines) and [SheenBidi](https://github.com/Tehreer/SheenBidi)
  (bidi), replacing lunasvg's text: the same font matching (family names,
  weight, style, stretch; generic families through fontconfig's aliases on
  Linux; per-character fallback), kerning, ligatures and complex scripts,
  bidi reordering, `letter-spacing`, `word-spacing`, `textLength` /
  `lengthAdjust`, `text-anchor`, `baseline-shift`, `dominant-baseline` /
  `alignment-baseline`, vertical `writing-mode`, `text-decoration`,
  `font-variant: small-caps`, `font-stretch`, `font-variation-settings`,
  `textPath`, `tref`, the `font` shorthand and `paint-order`. Fonts are
  loaded once per process, as upstream's: on Linux the directories of the
  fontconfig configuration (`FONTCONFIG_FILE` or `/etc/fonts/fonts.conf`),
  else `/usr/share/fonts`, `/usr/local/share/fonts`, `~/.fonts` and
  `~/.local/share/fonts`;
  `/Library/Fonts`, `/System/Library/Fonts` and `~/Library/Fonts` on macOS;
  `C:\Windows\Fonts` (and the user's fonts) on Windows.

**Fidelity**, measured against `@napi-rs/image` 1.16.0 itself (per pixel:
the largest difference of the premultiplied channels; an image *matches*
when fewer than 0.1% of its pixels differ by more than 32, is *close*
below 1%, *near* below 5%):

| Corpus | renderer | match | close | near | differs | errors |
| --- | --- | --- | --- | --- | --- | --- |
| resvg's test suite (1817 files) | napi-zig-image | 1643 | 88 | 20 | 47 | 19 (same as upstream) |
| | sharp (librsvg) | 999 | 137 | 365 | 297 | 19 |
| same, without `filters/` and `text/` (1001) | napi-zig-image | 885 | 41 | 17 | 46 | 12 |
| | sharp (librsvg) | 799 | 29 | 40 | 121 | 12 |
| `filters/` only (418) | napi-zig-image | 411 | 0 | 0 | 0 | 7 |
| `text/` only (398) | napi-zig-image | 347 | 47 | 3 | 1 | 0 |
| same, with resvg's test fonts on both sides | napi-zig-image | 344 | 46 | 4 | 4 | 0 |
| real-world icons and logos (995: gilbarbara/logos, Bootstrap Icons) | napi-zig-image | 993 | 2 | 0 | 0 | 0 |
| | sharp (librsvg) | 978 | 16 | 1 | 0 | 0 |

The errors are files upstream itself fails on (crashes or hangs in
recursive references, `feMorphology`) or rejects (invalid size, not UTF-8).
Both renderers used this machine's fonts (a Linux VM with DejaVu,
Liberation, FreeFont, Noto Color Emoji and others); the "test fonts" row points `FONTCONFIG_FILE` at a
configuration with the fonts of resvg's test suite and its aliases (see
`bench/README.md`), where only colour-font tests differ. `bench/svg-fidelity.mjs` makes these measurements.
`test/svg-parity.test.mjs` checks sizes, errors and backgrounds exactly and
a set of drawings with the metric above.

**Speed** (`bench/svg.mjs`, median of one render at a time, on a shared
4-vCPU VM where runs vary by 10-20%; details in `bench/README.md`):

| Case | napi-zig-image | @napi-rs/image | wasm | upstream's wasm |
| --- | ---: | ---: | ---: | ---: |
| Debian logo (1600x1600), raw pixels | 6.6 ms | 17.2 ms | 14.3 ms | 47.1 ms |
| 15 lines of 14 px text (1600x1200) | 10.2 ms | 27.0 ms | (no fonts) | (no fonts) |
| 300 shapes, gradients, dashes (4000x3000) | 152 ms | 299 ms | 197 ms | 607 ms |
| blur 40 + drop shadows (2000x2000) | 402 ms | 1282 ms | 505 ms | 2776 ms |
| google-meet logo (a large blur, 1000x1000) | 35 ms | 109 ms | 68 ms | 288 ms |

**Known differences** (where the resvg suite differs most):

- **Filters** follow resvg (every `fe*` primitive, filter regions,
  `primitiveUnits`, `color-interpolation-filters`, the CSS filter
  functions), and so do `mix-blend-mode`, `isolation`, `transform-origin`
  and `context-fill` / `context-stroke`.
- **Images**: `<image>` and `feImage` load PNG, JPEG, GIF (stb_image),
  WebP (libwebp) and SVG, from a data URL or a file path (relative to the
  working directory, as upstream); a nested SVG can only load data URLs,
  as in upstream.
- What still differs outside text is a few dozen edge cases: invalid or
  unusual attribute values (`fr` on radial gradients, invalid
  `gradientTransform`, some colour syntaxes, `background-color` on the
  root), `paint-order` with markers, `overflow` on markers, `em` units in
  dash arrays, and recursive masks and patterns.
- **Text**: colour glyphs (COLR, SVG, CBDT and sbix emoji fonts) are not
  drawn in colour as upstream draws them (only their plain outlines, if
  any, are filled with the text's paint); `text-rendering: optimizeSpeed` is anti-aliased. Glyph
  outlines come from HarfBuzz rather than skrifa, so edge pixels differ
  slightly, more on rotated glyphs (`textPath`). Fonts are matched among
  the same files as upstream's fontdb, so a font both find renders alike;
  macOS and Windows have no fontconfig, and fall back to fontdb's defaults
  (Times New Roman, Arial, Courier New, ...) as upstream does.
- Anti-aliasing differs slightly (plutovg uses FreeType's rasterizer), so
  edge pixels are not byte-identical; PNGs of the same SVG are therefore
  not byte-identical either.

## WebAssembly

The `@hunghg255/napi-zig-image-wasm32-wasi-threads` package is the whole library built
for WebAssembly with threads (shared memory and wasi-threads, like
upstream's `wasm32-wasip1-threads` build), run by
[emnapi](https://github.com/toyobayashi/emnapi).

- **Node.js, Bun, Deno**: `index.js` loads it where no native binary fits
  (or first, with `NAPI_ZIG_IMAGE_FORCE_WASI=1`, or upstream's
  `NAPI_RS_FORCE_WASI`; `=error` loads nothing else). `__napiBindingTarget`
  says which build loaded: `'native'` or `'wasm32-wasi'` (upstream's name
  for its threaded build).
- **Browsers**: `import { Transformer } from '@hunghg255/napi-zig-image'` resolves to
  `browser.mjs` (the `"browser"` condition), which instantiates the wasm
  package on import. As upstream's, it needs a cross-origin isolated page
  (`Cross-Origin-Opener-Policy: same-origin`,
  `Cross-Origin-Embedder-Policy: require-corp`), is best imported in a
  module Worker (the async methods run on wasm threads, which the page's
  main thread may not wait for), and needs a `Buffer` polyfill on
  `globalThis` before it is imported (the encoders return `Buffer`s). The
  `.wasm` and the thread worker are found with `new URL(...,
  import.meta.url)` (Vite and webpack copy them); for esbuild and Rollup,
  `@hunghg255/napi-zig-image/wasm32-wasi-threads/load`, `/wasm` and `/worker` are
  there (see napi-zig's WebAssembly guide).

What works: every codec and operation of the native build (PNG, JPEG,
WebP, AVIF, JPEG XL, TIFF, BMP, ICO, PNM, DDS, HDR, TGA, SVG, the
optimizers, every pixel operation), synchronously and asynchronously, with
byte for byte the same output as the native build (AVIF too, at the same
thread count; `npm run test:wasm` runs the whole suite, 333 tests pass).
The differences:

- **HEIC** fails with upstream's message ("only supported on macOS and
  Windows"), as in upstream's wasm build: there is no OS codec.
- **SVG text** is not drawn: there are no system fonts (upstream's wasm
  build finds none either). `<image>` elements with a file path are
  skipped: the module is given no directory (upstream's Node.js loader
  preopens the file system).
- `resize()` with Lanczos3 can land 1 level apart from the native build:
  `sin` / `cos` come from wasi-libc (musl) instead of glibc. Upstream's
  wasm build differs from its native one the same way (and from this one,
  not at all).
- `losslessCompressPng()`, `pngQuantize()` and AVIF encoding use one
  thread per call (a wasm thread is a JS worker); concurrent calls run on
  the pool (4 threads).
- `compressJpeg`, `losslessCompressPng` and `pngQuantize` work (upstream
  skips their tests on wasm).

The module is 8.8 MB (2.6 MB gzipped; upstream's is 12.2 MB). It is built
with SIMD128 (libwebp, Highway / libjxl and the Zig `@Vector` kernels) and
the exception-handling proposal (setjmp / longjmp in libjpeg and libaom),
which every engine with wasm threads supports
(Node.js 22+, this package's minimum; Chrome 95+, Firefox 100+, Safari 16.4+); its memory grows
up to 4 GiB. Speed is about 2-4x below the native build, and on par with
or faster than upstream's wasm build (`bench/README.md`).

Every `Transformer` tells the JS engine how much memory it holds (its
input, decoded pixels and overlays; on wasm, returned `Buffer`s too, which
are views of the module's memory), so that the garbage collector collects
them in time (`src/extmem.zig`). Natively that is
`napi_adjust_external_memory`; on wasm, where emnapi only counts it, the
count is mirrored by untouched 32 MiB `ArrayBuffer`s, which the engine
does count. Without it, a long-running loop such as
`await Transformer.fromSvg(svg).rawPixels()` ran the wasm build out of
memory after about 125 calls ("Out of memory", as upstream's wasm build
still does) and grew the native build to gigabytes of RSS; both now stay
at a few hundred MB. Finalizers only run when the event loop turns, so a
fully synchronous loop (`*Sync()` without ever awaiting) still holds every
`Transformer` it makes until it yields.

How it is built, and the napi-zig / Zig 0.17.1 problems worked around:

- napi-zig links no libc into a threaded wasm module, and Zig 0.17.1
  cannot build its own for one: `lib/c/malloc.zig` uses
  `std.heap.WasmAllocator`, a compile error without `single_threaded`.
  `npm run build:wasm` (`scripts/with-wasm-zig.mjs`) builds with
  `ZIG_LIB_DIR` on a copy of Zig's lib directory (symbolic links) whose
  `malloc.zig` compiles; `src/wasm_libc.zig` replaces libc's weak
  allocator symbols with thread-safe ones over napi-zig's heap.
- `index.js` and `browser.mjs` add `__napiBindingTarget` themselves:
  napi-zig before 1.23 turned a leading `__` in an export's name into `_`.
- `src/c/wasm_preopens.c` keeps wasi-libc's start-up scan of preopened
  directories out of the link: napi-zig's browser WASI before 1.23
  answered `fd_prestat_get` with `ENOSYS`, which made that scan exit with
  code 71. The module has no use for preopens either way.

## Building

Requirements: Zig 0.17.1, Node.js >= 22, and `nasm` on x86-64 for mozjpeg's
and libaom's SIMD (without it the build falls back to the C code paths).

```sh
npm ci
npm run build        # host build (native CPU) -> napi-zig-image.<target>.node
npm run build:all    # every prebuilt target (cross-compiled with Zig's C compiler)
npm run build:wasm   # the WebAssembly build only (wasm32-wasi-threads)
npm test             # node:test suites in test/
npm run test:wasm    # the same suites against the WebAssembly build
npm run test:browser # the WebAssembly build in Chromium (needs playwright)
npm run test:zig     # Zig unit tests (zig build test)
npm run bench        # see bench/README.md
```

The documentation site (VitePress, deployed to GitHub Pages by
`.github/workflows/pages.yml`):

```sh
npm run build:wasm                       # the demo uses the WebAssembly build
cd website && npm ci
npm run docs:dev                         # or docs:build, then docs:preview
```

The C/C++ libraries (libdeflate, mozjpeg, libwebp, libaom, libavif, libjxl, Highway, skcms, lunasvg, plutovg) are vendored in `deps/` with
their licenses and upstream commits (see `deps/README.md`). `build.zig`
compiles them with Zig's C compiler, so there is no CMake and no system
library dependency.

## Tests

- `test/transformer.test.mjs`: upstream's `transformer.spec.mjs`, ported to
  `node:test`.
- `test/optimize.test.mjs`: upstream's `optimize.spec.mjs`.
- `test/optimize-parity.test.mjs`: the optimizers compared with `@napi-rs/image`.
- `test/formats.test.mjs`: AVIF, TIFF, BMP, ICO, PNM, DDS, HDR and TGA
  against `@napi-rs/image`: pixels, metadata, encoder bytes and the errors
  for truncated and corrupted files (fixtures in `test/fixtures/formats`,
  written by Pillow and ImageMagick).
- `test/tiff.test.mjs`: TIFF with JPEG and CCITT compression against
  `@napi-rs/image` (fixtures in `test/fixtures/tiff`, written by libtiff's
  `tiffcp` and Pillow, plus libtiff's `testfax4.tiff`).
- `test/jxl.test.mjs`: upstream's `jxl.spec.mjs`, plus every JXL fixture
  compared with `@napi-rs/image`.
- `test/heic.test.mjs`: upstream's `heic.spec.mjs` with its platform gating
  (the ImageIO / WIC tests run on the macOS and Windows CI runners only).
- `test/parity.test.mjs`: every operation compared with `@napi-rs/image` on
  the same input.
- `test/transformer-svg.test.mjs`: upstream's `transformer-svg.spec.mjs`.
- `test/svg-parity.test.mjs`: `fromSvg()` compared with `@napi-rs/image`
  (sizes, errors, backgrounds, and rendering with a pixel metric).
- `test/memory.test.mjs`: long loops of `Transformer`s stay within bounded
  memory (the WebAssembly build ran out of memory in them before
  `src/extmem.zig`).
- `test/browser/`: the WebAssembly build in a module worker of a
  cross-origin isolated page in Chromium (Playwright): resize and encode.

`npm run test:wasm` runs the suites with `NAPI_ZIG_IMAGE_FORCE_WASI=error`
(the WebAssembly build only; `@napi-rs/image`, the reference, stays native):
333 pass, 33 skipped (the 21 skipped natively on Linux, plus the 12 SVG
text cases).

## Releasing

CI publishes to npm when a `v*` tag is pushed. It publishes the main
package and one package per target, then creates the GitHub release.

1. Bump `version` in `package.json` on `main` through a pull request, for
   example with `npm version 0.2.0 --no-git-tag-version`.
2. Start the release in one of two ways:
   - Go to Actions > **Release** > *Run workflow* on `main` and enter the
     version. The workflow checks it against `package.json`, creates the
     tag `v0.2.0`, and starts CI on that tag.
   - Push the tag yourself: `git tag -a v0.2.0 -m v0.2.0 && git push origin v0.2.0`.
3. The `publish` job runs once every test job has passed. It fails if the
   tag does not match `package.json`.
   - A prerelease version such as `0.2.0-beta.1` is published under the
     `next` dist-tag and gets a prerelease on GitHub.
   - Packages are published with the `NPM_TOKEN` repository secret, or
     with npm trusted publishing for any package that trusts `ci.yml`.

## License

MIT. See [LICENSE](./LICENSE) for this project and the attribution of the
ported code (@napi-rs/image, image-rs, fast_image_resize, rexif). The
vendored C libraries keep their own licenses in `deps/`.
