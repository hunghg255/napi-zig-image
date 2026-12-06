# Transformer

```ts
import { Transformer } from '@hunghg255/napi-zig-image'
```

A `Transformer` holds one image and a list of operations. The operations
return the Transformer itself, so they chain, and run when an output method
is called. Output methods come in pairs: the async one returns a
`Promise<Buffer>` and runs on a worker thread (most take an `AbortSignal`
last); the `*Sync` one returns the `Buffer` directly.

```ts
const out = await new Transformer(input)
  .rotate()
  .resize({ width: 400, filter: ResizeFilterType.Lanczos3 })
  .unsharpen(1, 4)
  .webp(80)
```

## Creating one

### `new Transformer(input)`

```ts
constructor(input: Uint8Array)
```

An encoded image: PNG, JPEG, WebP, AVIF, JPEG XL, TIFF, BMP, ICO, PNM,
DDS, Radiance HDR, and HEIC on macOS and Windows. The format is detected
from the bytes. Decoding happens when an output method runs, so a bad file
rejects there.

### `Transformer.fromSvg(input, background?)`

```ts
static fromSvg(input: string | Uint8Array, background?: string | null): Transformer
```

Rasterizes an SVG (or gzip-compressed svgz) at its own size, scaled up by
the smallest power of two that makes it at least 1000 px wide or tall, as
upstream does. `background` is any CSS colour, such as
`'rgba(255, 255, 255, .8)'`; without it the background is transparent.
`metadata()` reports the format as `"svg"`.

### `Transformer.fromRgbaPixels(input, width, height)`

```ts
static fromRgbaPixels(input: Uint8Array | Uint8ClampedArray, width: number, height: number): Transformer
```

Straight (not premultiplied) 8-bit RGBA, `width * height * 4` bytes: a
canvas's `ImageData.data`, or the output of `rawPixels()`.

## Reading

### `metadata(withExif?, signal?)` / `metadataSync(withExif?)`

```ts
metadata(withExif?: boolean | null, signal?: AbortSignal | null): Promise<Metadata>
```

Width, height, format and [colour type](./types#jscolortype) of the image,
and with `withExif` its EXIF tags and orientation. See
[`Metadata`](./types#metadata).

### `rawPixels(signal?)` / `rawPixelsSync()`

The decoded pixels, after the operations, in native byte order, in the
image's own colour type (RGBA8 for most inputs).

## Operations

| Method | What it does |
| --- | --- |
| `rotate(orientation?)` | Applies the EXIF orientation; an [`Orientation`](./types#orientation) given here overrides it. |
| `resize(width, height?, filter?, fit?)` | Resizes with image-rs' filters. Without `height` the aspect ratio is kept. Also takes a [`ResizeOptions`](./types#resizeoptions) object. Defaults: `Lanczos3`, `ResizeFit.Cover`. |
| `fastResize(options)` | Resizes with fast_image_resize's SIMD convolution. [`FastResizeOptions`](./types#fastresizeoptions): `width`, `height?`, `filter?` (default `Lanczos3`), `fit?`. |
| `crop(x, y, width, height)` | Cuts out the rectangle. |
| `blur(sigma)` | Gaussian blur; `sigma` is its strength. |
| `unsharpen(sigma, threshold)` | Unsharp mask: blur by `sigma`, sharpen where the difference exceeds `threshold`. |
| `filter3x3(kernel)` | Convolves with a 3×3 kernel of 9 numbers. |
| `grayscale()` | Converts to luma (with alpha, if any). |
| `invert()` | Inverts the colours. |
| `adjustContrast(contrast)` | Negative values lower the contrast, positive values raise it. |
| `brighten(brightness)` | Adds to each channel; negative values darken. |
| `huerotate(degrees)` | Rotates the hue, like CSS `hue-rotate()`. |
| `opacity(factor)` | Multiplies alpha by `factor` (0 to 1), adding an alpha channel if needed. |
| `overlay(onTop, x, y)` | Draws an encoded image on top at (x, y), source-over. |
| `composite(onTop, options?)` | Composites an encoded image with a [blend mode](./types#blendmode), [gravity](./types#gravity) or offsets, tiling and opacity, as sharp does. See [`CompositeOptions`](./types#compositeoptions). |

```ts
// A watermark in the bottom-right corner, at 60% opacity.
const marked = await new Transformer(photo)
  .composite(logoPng, { gravity: Gravity.SouthEast, opacity: 0.6 })
  .jpeg(85)
```

::: warning Order and repetition
As in @napi-rs/image, a Transformer records each operation once (calling
one again replaces its arguments) and applies them in a fixed order,
whatever order they were called in:

`rotate` → `resize` → `fastResize` → `grayscale` → `invert` →
`adjustContrast` → `blur` → `unsharpen` → `filter3x3` → `brighten` →
`huerotate` → `opacity` → `crop` → `overlay` / `composite` (these two add a layer per call, in call order)

So `crop()` cuts from the resized image. To crop first, crop in one
Transformer, encode losslessly (`rawPixels()` and `fromRgbaPixels()`, or
`png()`), and resize in a second one.
:::

`composite()` works at the base image's own depth (8-bit, 16-bit or 32-bit
float) and keeps its colour type, so an opaque base never gains an alpha
channel. The overlay must be the same size as the base or smaller; `left`
and `top` go together.

## Encoding

| Async | Sync | Output |
| --- | --- | --- |
| `png(options?, signal?)` | `pngSync(options?)` | PNG. [`PngEncodeOptions`](./types#pngencodeoptions): `compressionType`, `filterType`. |
| `jpeg(quality?, signal?)` | `jpegSync(quality?)` | JPEG through mozjpeg; quality 0-100, default 90. |
| `webp(quality?, signal?)` | `webpSync(quality?)` | Lossy WebP; quality 0-100. |
| `webpLossless(signal?)` | `webpLosslessSync()` | Lossless WebP. |
| `avif(options?, signal?)` | `avifSync(options?)` | AVIF through libavif and libaom. [`AvifConfig`](./types#avifconfig): `quality`, `alphaQuality`, `speed`, `threads`, `chromaSubsampling`. |
| `heic(options?, signal?)` | `heicSync(options?)` | HEIC through the OS encoder; macOS and Windows only. [`HeicConfig`](./types#heicconfig). |
| `bmp(signal?)` | `bmpSync()` | BMP. |
| `ico(signal?)` | `icoSync()` | ICO with a PNG entry; at most 256×256. |
| `tiff(signal?)` | `tiffSync()` | Uncompressed TIFF. |
| `pnm(signal?)` | `pnmSync()` | PAM (PNM P7). |
| `tga(signal?)` | `tgaSync()` | TGA. |
| `farbfeld(signal?)` | `farbfeldSync()` | Fails, as upstream's does. |

Each returns a `Buffer` (a `Uint8Array` subclass). Encoders follow
image-rs' rules for colour types: PNG, ICO and PNM have no 32-bit float
encoding, so a float image (HDR, float TIFF) goes to WebP, JPEG or AVIF, or
is converted first.

```ts
const avif = await new Transformer(input).avif({
  quality: 60,
  speed: 6,
  chromaSubsampling: ChromaSubsampling.Yuv420,
})
```

## Cancelling

The async methods take an `AbortSignal`. A task that has not started when
the signal fires rejects with an `AbortError`.

```ts
const controller = new AbortController()
setTimeout(() => controller.abort(), 100)
await new Transformer(input).avif(null, controller.signal)
```
