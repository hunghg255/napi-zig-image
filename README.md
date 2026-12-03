# napi-zig-image

A port of [`@napi-rs/image`](https://github.com/Brooooooklyn/Image) to Zig,
built as a Node.js addon with [napi-zig](https://www.npmjs.com/package/@hunghg255/napi-zig-cli).
The JavaScript API is the one in `@napi-rs/image@1.16.0`'s `index.d.ts`: the
same class and function names, signatures, enums, defaults and error messages.
Features that are not ported yet still exist, but they throw (or reject with)
`"<feature> is not implemented yet in napi-zig-image"`. They are listed in the
[TODO](#todo) below.

```js
import { Transformer, ResizeFilterType } from 'napi-zig-image'

const webp = await new Transformer(input)
  .rotate()                       // apply the EXIF orientation
  .resize(450, null, ResizeFilterType.Lanczos3)
  .webp(75)
```

Status: **phase 2** (phase 1: PNG, JPEG, WebP and every pixel operation;
phase 2: AVIF and the image-rs formats).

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
| Decode TIFF (strips, tiles, planar; none / LZW / PackBits / Deflate; predictors; gray 1/8/16, RGB(A) 8/16/32F, CMYK) | Zig port of the `tiff` crate (`src/formats/tiff.zig`) |
| Decode BMP (1-32 bits, bitfields, RLE4/8), ICO (PNG and BMP entries), PNM (P1-P7), DDS (DXT1/3/5), Radiance HDR | Zig ports of image-rs' codecs (`src/formats/`) |
| Encode BMP, ICO, TIFF, PNM (PAM), TGA (`bmp()`, `ico()`, `tiff()`, `pnm()`, `tga()`) | Zig, byte-identical to upstream (ICO: same header, see below) |
| `rawPixels()`, `Transformer.fromRgbaPixels()` | yes |
| `metadata()`, `rotate()`, `grayscale()`, `invert()`, `adjustContrast()`, `brighten()`, `huerotate()`, `opacity()`, `crop()` | yes, in Zig with `@Vector` |
| `resize()` (image-rs filters, `ResizeFit`) | yes, byte-identical to upstream |
| `fastResize()` (fast_image_resize algorithms, `ResizeFit`) | yes, byte-identical to upstream |
| `blur()`, `unsharpen()`, `filter3x3()` | yes |
| `overlay()`, `composite()` (25 blend modes, gravity, tiling) | yes |
| `losslessCompressPng()`, `compressJpeg()`, `pngQuantize()` | oxipng port (`src/oxipng.zig`), mozjpeg, upstream's quantizer port (`src/quantize.zig`) |
| Async (`Promise`) and `*Sync` variants, `AbortSignal` | yes |
| Prebuilt targets | linux x64/arm64 (gnu, musl), darwin x64/arm64, win32 x64/arm64 |

## TODO

Each of these exists in the API and throws or rejects with a clear
"not implemented yet" error.

- [ ] TIFF with JPEG or CCITT Group 4 compression (upstream: zune-jpeg / fax34)
- [ ] **SVG**: `Transformer.fromSvg()` (resvg)
- [ ] the wasm (`wasm32-wasi`) build and the `__napiBindingTarget` export
- [ ] run-time CPU dispatch (AVX2 / Neon) for the Zig `@Vector` kernels

The upstream tests for these features are in `test/todo.test.mjs` as `todo`.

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
- **ICO** entries are PNG, as upstream, but encoded with this port's PNG
  encoder (fast settings), so the payload is not byte-identical; the header
  and the decoded pixels are the same.
- **Formats upstream does not decode** (GIF, OpenEXR, Farbfeld, QOI, and
  TGA, which image-rs never detects) fail with upstream's message, and
  `farbfeld()` fails as upstream's does. TIFF with JPEG or Group 4
  compression fails as an unsupported compression (upstream decodes it).
- **JPEG XL** is decoded with libjxl and skcms (upstream: jxl-rs and
  moxcms). Lossless sRGB, PQ / HLG (non-XYB) and orientation fixtures match
  upstream exactly; wide-gamut and lossy files are within 1 level. Upstream's
  tone mapping is ported, but XYB-coded HDR files go through a different
  inverse XYB / colour pipeline, so they can differ by much more (up to
  ~5000 of 65535 on saturated PQ colours); against libjxl's own `djxl` this
  port is the closer one. The error messages after the
  "Decode jxl image failed: " prefix are libjxl's, not jxl-rs'.
- **HEIC** goes through the same OS APIs as upstream; the frameworks / COM
  interfaces are loaded at run time (dlopen on macOS, vtables on Windows),
  so cross-compiling needs no SDK.
- **PNG decoding** does not check chunk CRCs (the png crate rejects a
  critical chunk with a bad CRC).
- The binary is 8.1-11.7 MB per target (upstream: about 22 MB); libaom (AV1
  encoder and decoder with its SIMD) is about 5.5-7.8 MB of it, and libjxl
  (with libc++) 1.1-1.6 MB.

## Building

Requirements: Zig 0.17.1, Node.js >= 22, and `nasm` on x86-64 for mozjpeg's
and libaom's SIMD (without it the build falls back to the C code paths).

```sh
npm ci
npm run build        # host build (native CPU) -> napi-zig-image.<target>.node
npm run build:all    # every prebuilt target (cross-compiled with Zig's C compiler)
npm test             # node:test suites in test/
npm run test:zig     # Zig unit tests (zig build test)
npm run bench        # see bench/README.md
```

The C/C++ libraries (libdeflate, mozjpeg, libwebp, libaom, libavif, libjxl, Highway, skcms) are vendored in `deps/` with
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
- `test/jxl.test.mjs`: upstream's `jxl.spec.mjs`, plus every JXL fixture
  compared with `@napi-rs/image`.
- `test/heic.test.mjs`: upstream's `heic.spec.mjs` with its platform gating
  (the ImageIO / WIC tests run on the macOS and Windows CI runners only).
- `test/parity.test.mjs`: every operation compared with `@napi-rs/image` on
  the same input.
- `test/todo.test.mjs`: upstream tests for features that are not ported yet.

## License

MIT. See [LICENSE](./LICENSE) for this project and the attribution of the
ported code (@napi-rs/image, image-rs, fast_image_resize, rexif). The
vendored C libraries keep their own licenses in `deps/`.
