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

Status: **phase 1** (foundation: PNG, JPEG, WebP and every pixel operation).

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

- [ ] **AVIF**: `avif()`/`avifSync()` and AVIF decoding (libavif with aom or dav1d)
- [ ] **HEIC**: `heic()`/`heicSync()` and decoding (ImageIO on macOS, WIC on Windows)
- [ ] **TIFF, BMP, ICO, PNM, TGA, Farbfeld** encoders (`tiff()`, `bmp()`, `ico()`, `pnm()`, `tga()`, `farbfeld()` and `*Sync`)
- [ ] Decoding GIF, TIFF, BMP, ICO, PNM, TGA, DDS, HDR, OpenEXR, Farbfeld, QOI
- [ ] **SVG**: `Transformer.fromSvg()` (resvg)
- [ ] **JPEG XL** decoding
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
- The binary is 1.3-2.4 MB per target (upstream: about 22 MB).

## Building

Requirements: Zig 0.17.1, Node.js >= 22, and `nasm` on x86-64 for mozjpeg's
SIMD (without it the build falls back to the C code paths).

```sh
npm ci
npm run build        # host build (native CPU) -> napi-zig-image.<target>.node
npm run build:all    # every prebuilt target (cross-compiled with Zig's C compiler)
npm test             # node:test suites in test/
npm run test:zig     # Zig unit tests (zig build test)
npm run bench        # see bench/README.md
```

The C libraries (libdeflate, mozjpeg, libwebp) are vendored in `deps/` with
their licenses and upstream commits (see `deps/README.md`). `build.zig`
compiles them with Zig's C compiler, so there is no CMake and no system
library dependency.

## Tests

- `test/transformer.test.mjs`: upstream's `transformer.spec.mjs`, ported to
  `node:test`.
- `test/optimize.test.mjs`: upstream's `optimize.spec.mjs` (AVIF parts as `todo`).
- `test/optimize-parity.test.mjs`: the optimizers compared with `@napi-rs/image`.
- `test/parity.test.mjs`: every operation compared with `@napi-rs/image` on
  the same input.
- `test/todo.test.mjs`: upstream tests for features that are not ported yet.

## License

MIT. See [LICENSE](./LICENSE) for this project and the attribution of the
ported code (@napi-rs/image, image-rs, fast_image_resize, rexif). The
vendored C libraries keep their own licenses in `deps/`.
