# Formats

`new Transformer(bytes)` detects the format from the bytes. "Read" means
it decodes; "write" that an output method encodes it.

| Format | Read | Write | Output method | Engine | Notes |
| --- | :---: | :---: | --- | --- | --- |
| PNG | yes | yes | `png()`, `losslessCompressPng()`, `pngQuantize()` | Zig codec + libdeflate; oxipng and quantizer ports | All colour types and bit depths, interlaced, `tRNS`. |
| JPEG | yes | yes | `jpeg()`, `compressJpeg()` | mozjpeg | NASM / Neon SIMD natively. |
| WebP | yes | yes | `webp()`, `webpLossless()` | libwebp | Lossy, lossless, alpha. |
| AVIF | yes | yes | `avif()` | libavif + libaom | |
| JPEG XL | yes | | | libjxl + skcms | First frame, upright, in sRGB; PQ / HLG tone mapped as upstream. |
| HEIC | yes | yes | `heic()` | ImageIO (macOS), WIC (Windows) | Other platforms and WebAssembly fail with upstream's message. |
| TIFF | yes | yes | `tiff()` | Zig port of the `tiff` crate | Strips, tiles, planar; none, LZW, PackBits, Deflate, JPEG, CCITT G4; predictors; gray 1/8/16, RGB(A) 8/16/32F, CMYK. Writes uncompressed. |
| SVG | yes | | `Transformer.fromSvg()` | Zig front end + lunasvg + plutovg | svgz too. No text in WebAssembly. See [SVG](../guide/differences#svg). |
| BMP | yes | yes | `bmp()` | Zig port of image-rs | 1-32 bits, bitfields, RLE4/8. |
| ICO | yes | yes | `ico()` | Zig port of image-rs | PNG and BMP entries; writes one PNG entry, at most 256×256. |
| PNM | yes | yes | `pnm()` | Zig port of image-rs | P1-P7; writes PAM. |
| TGA | | yes | `tga()` | Zig | image-rs never detects TGA input, so neither does upstream. |
| DDS | yes | | | Zig port of image-rs | DXT1, DXT3, DXT5. |
| HDR | yes | | | Zig port of image-rs | Radiance RGBE, as 32-bit float RGB. |
| Raw RGBA | yes | yes | `Transformer.fromRgbaPixels()`, `rawPixels()` | | |

These fail with upstream's message, as in `@napi-rs/image`: GIF, OpenEXR,
Farbfeld and QOI input, and `farbfeld()`. In a browser, decode them with
`createImageBitmap()` and a canvas, then hand the pixels to
`Transformer.fromRgbaPixels()`; the [demo](../demo) does this for GIF.

## Colour types

Encoders take the colour types image-rs gives them. PNG, ICO and PNM have
no 32-bit float form, so an HDR or float TIFF image goes to WebP, JPEG or
AVIF (which convert), or to TIFF.

## In WebAssembly

Every format above works in the `wasm32-wasi-threads` build except HEIC
(no OS codec) and SVG text (no fonts). See the
[WebAssembly guide](../guide/webassembly#native-differences).
