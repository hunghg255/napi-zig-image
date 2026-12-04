# Differences from @napi-rs/image

The JavaScript API is the one in `@napi-rs/image@1.16.0`'s `index.d.ts`:
the same class and function names, signatures, enums, defaults and error
messages. Every feature of that API is ported. What follows is where the
output, or the way it is made, is not identical.

## Byte for byte the same

- **PNG and WebP** output, and every pixel operation on PNG input, match
  upstream byte for byte (`unsharpen` within 1 level). Upstream's quirks are
  kept on purpose: fast_image_resize's double alpha premultiply, and
  `ResizeFit.Cover` cropping right and bottom.
- `resize()` (image-rs' filters) and `fastResize()` (fast_image_resize's
  fixed-point convolution) are byte-identical, at every SIMD level.
- **`losslessCompressPng()`** (a port of oxipng 10.2.1 on libdeflate),
  **`pngQuantize()`** (a port of upstream's own quantizer) and
  **`compressJpeg()`** without a quality (mozjpeg's lossless transcode).
- **BMP, ICO, TIFF, PNM and TGA** encoders, and the decoded pixels of
  TIFF, BMP, ICO, PNM, DDS and HDR.

## Different encoders or decoders

| Area | napi-zig-image | @napi-rs/image | What changes |
| --- | --- | --- | --- |
| JPEG encoding | mozjpeg (`JCP_FASTEST`, optimised Huffman tables, 4:2:0) | image-rs' baseline encoder | About 20% smaller at the same quality, and faster; not byte-identical. |
| JPEG decoding | libjpeg's IDCT and upsampling (mozjpeg) | zune-jpeg | Pixels can differ by a few levels. |
| `compressJpeg()` with quality below 100 | mozjpeg, maximum-compression profile with trellis quantisation | image-rs' baseline encoder | About 36% smaller at quality 75, slower. A truncated input can fail with a different message. |
| AVIF | libaom 3.15 + libavif 1.4, tuned for SSIM as upstream | libaom 3.11 (encode), dav1d (decode), libavif 1.0 | Decoding is bit-exact; encoded files differ by a few bytes. |
| ICO | PNG entries from this port's PNG encoder (fast settings) | PNG entries | Same header and decoded pixels; the payload is not byte-identical. |
| TIFF with JPEG compression | mozjpeg | zune-jpeg | Pixels can differ by a level or so. Same accepted variants and errors. |
| JPEG XL | libjxl + skcms, upstream's tone mapping ported | jxl-rs + moxcms | Lossless sRGB, PQ / HLG (non-XYB) and orientation match exactly; wide-gamut and lossy files within 1 level; XYB-coded HDR files can differ more. Error messages after `Decode jxl image failed: ` are libjxl's. |
| HEIC | the same OS APIs, loaded at run time | ImageIO, WIC | Cross-compiling needs no SDK. |
| PNG decoding | does not check chunk CRCs | the png crate rejects a bad CRC on a critical chunk | A damaged file may decode here. |
| SVG | Zig front end + lunasvg + plutovg | resvg | See below. |

**Formats upstream does not decode** (GIF, OpenEXR, Farbfeld, QOI, and TGA,
which image-rs never detects) fail with upstream's message, and
`farbfeld()` fails as upstream's does.

**SIMD**: the portable x86-64 binaries carry the hot Zig kernels
(`fastResize`, `resize`, the PNG filters, `pngQuantize`, `blur`) three
times, for baseline x86-64, x86-64-v3 (AVX2) and x86-64-v4 (AVX-512), and
pick one at run time; every level gives the same bytes. `NZI_SIMD=baseline`
or `NZI_SIMD=x86-64-v3` caps the level.

**Size**: about 9-13 MB per native target against about 22 MB upstream.
libaom is 5.5-7.8 MB of it, libjxl (with libc++) 1.1-1.6 MB, SVG rendering
0.8-1.1 MB plus about 1 MB for text (HarfBuzz, SheenBidi, the layout).

## SVG

`Transformer.fromSvg()` does what upstream's does: the same accepted inputs
(string, `Uint8Array` / `Buffer`, gzip-compressed svgz), the same raster
size (the SVG's size, scaled by the smallest power of two that makes it at
least 1000 px wide or tall), the same background parsing, straight RGBA,
format `"svg"`, and the same error messages. Porting resvg and its text
stack would be some 60k lines of Rust, so the work is split:

- **In Zig**: everything that decides *whether* and *at which size* an SVG
  renders, and the errors: a port of roxmltree, usvg's root checks, size
  resolution, element filtering, `<style>` sheets, whitespace handling of
  text, and svgtypes' colour parser for `background`.
- **In C/C++**: rendering with [lunasvg](https://github.com/sammycage/lunasvg)
  and [plutovg](https://github.com/sammycage/plutovg), with small changes so
  it matches resvg more often.
- **Text**: a C++ port of usvg's text layout and of fontdb, on HarfBuzz and
  SheenBidi: the same font matching, kerning, ligatures, complex scripts,
  bidi, `textPath`, vertical writing modes and the rest.

### Fidelity

Measured against `@napi-rs/image` 1.16.0 itself. Per pixel, the largest
difference of the premultiplied channels; an image *matches* when fewer than
0.1% of its pixels differ by more than 32, is *close* below 1%, *near*
below 5%.

| Corpus | Renderer | Match | Close | Near | Differs | Errors |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| resvg's test suite (1817 files) | napi-zig-image | 1643 | 88 | 20 | 47 | 19 |
| | sharp (librsvg) | 999 | 137 | 365 | 297 | 19 |
| without `filters/` and `text/` (1001) | napi-zig-image | 885 | 41 | 17 | 46 | 12 |
| | sharp (librsvg) | 799 | 29 | 40 | 121 | 12 |
| `filters/` only (418) | napi-zig-image | 411 | 0 | 0 | 0 | 7 |
| `text/` only (398) | napi-zig-image | 347 | 47 | 3 | 1 | 0 |
| real-world icons and logos (995) | napi-zig-image | 993 | 2 | 0 | 0 | 0 |
| | sharp (librsvg) | 978 | 16 | 1 | 0 | 0 |

The errors are files upstream itself fails on or rejects. What still
differs:

- A few dozen edge cases outside text: unusual attribute values (`fr` on
  radial gradients, invalid `gradientTransform`, some colour syntaxes),
  `paint-order` with markers, `overflow` on markers, `em` units in dash
  arrays, recursive masks and patterns.
- **Text**: colour glyphs (emoji fonts) are not drawn in colour;
  `text-rendering: optimizeSpeed` is anti-aliased; glyph outlines come from
  HarfBuzz rather than skrifa, so edge pixels differ slightly.
- Anti-aliasing differs slightly (plutovg uses FreeType's rasterizer), so
  PNGs of the same SVG are not byte-identical.
- In WebAssembly, text is not drawn at all: there are no fonts.
