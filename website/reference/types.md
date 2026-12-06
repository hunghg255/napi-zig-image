# Enums & option types

Every enum is a real TypeScript `enum` exported by the package, with the
same numeric values as `@napi-rs/image`.

```ts
import { ResizeFilterType, ResizeFit, ChromaSubsampling } from '@hunghg255/napi-zig-image'
```

## Options

### `ResizeOptions`

For `resize()`. Without `height`, the height follows the aspect ratio.

```ts
interface ResizeOptions {
  width: number
  height?: number
  filter?: ResizeFilterType // default Lanczos3
  fit?: ResizeFit           // default Cover
}
```

### `FastResizeOptions`

For `fastResize()`.

```ts
interface FastResizeOptions {
  width: number
  height?: number
  filter?: FastResizeFilter // default Lanczos3
  fit?: ResizeFit           // default Cover
}
```

### `PngEncodeOptions`

For `png()`.

```ts
interface PngEncodeOptions {
  compressionType?: CompressionType // default Default
  filterType?: FilterType           // default NoFilter
}
```

### `AvifConfig`

For `avif()`.

| Field | Default | |
| --- | --- | --- |
| `quality` | `80` | 0-100; 100 is lossless. |
| `alphaQuality` | `90` | 0-100, for the alpha channel. |
| `speed` | `5` | 1 (slow, small) to 10 (fast). |
| `threads` | | Encoder threads; 0 matches the core count. One per call in WebAssembly. |
| `chromaSubsampling` | `Yuv444` | A [`ChromaSubsampling`](#chromasubsampling). |

### `HeicConfig`

For `heic()`, on macOS (ImageIO) and Windows (WIC).

| Field | Default | |
| --- | --- | --- |
| `quality` | `80` | 0-100. macOS caps the compression quality at 0.9: ImageIO has no lossless HEIC. |
| `bitDepth` | source | 8 or 10. Windows encodes 8-bit only and rejects 10. |

### `CompositeOptions`

For `composite()`.

| Field | Default | |
| --- | --- | --- |
| `left`, `top` | | Offsets in pixels; give both or neither. They take precedence over `gravity`. |
| `gravity` | `Center` | A [`Gravity`](#gravity) anchor, used without offsets. |
| `blend` | `Over` | A [`BlendMode`](#blendmode). |
| `tile` | `false` | Repeat the overlay over the whole base. |
| `opacity` | `1` | Multiplies the overlay's alpha (0-1). |

### `PNGLosslessOptions`, `PngQuantOptions`, `JpegCompressOptions`

The options of the optimizers: see [Optimizers](./optimizers).

### `Metadata`

What `metadata()` returns.

```ts
interface Metadata {
  width: number
  height: number
  format: string                // 'png', 'jpeg', 'webp', 'avif', 'jxl', 'tiff', 'svg', ...
  colorType: JsColorType
  orientation?: number          // with metadata(true), from EXIF
  exif?: Record<string, string> // with metadata(true)
}
```

## Enums

### `ResizeFilterType`

The filters of `resize()` (image-rs).

| Name | Value | |
| --- | ---: | --- |
| `Nearest` | 0 | Nearest neighbour. |
| `Triangle` | 1 | Linear. |
| `CatmullRom` | 2 | Cubic. |
| `Gaussian` | 3 | Gaussian. |
| `Lanczos3` | 4 | Lanczos with window 3. |

### `FastResizeFilter`

The filters of `fastResize()` (fast_image_resize).

| Name | Value | |
| --- | ---: | --- |
| `Box` | 0 | Each source pixel contributes with equal weight; nearest when upscaling. |
| `Bilinear` | 1 | Linear interpolation. |
| `Hamming` | 2 | Bilinear's speed, downscaling quality close to bicubic. |
| `CatmullRom` | 3 | Catmull-Rom bicubic. |
| `Mitchell` | 4 | Mitchell–Netravali bicubic. |
| `Lanczos3` | 5 | Lanczos with window 3. |

### `ResizeFit`

| Name | Value | |
| --- | ---: | --- |
| `Cover` | 0 | Keep the aspect ratio and cover both dimensions, cropping the overflow (right and bottom, as upstream). |
| `Fill` | 1 | Stretch to both dimensions. |
| `Inside` | 2 | Keep the aspect ratio and fit inside both dimensions. |

### `Orientation`

The EXIF orientations, for `rotate()`.

| Name | Value |
| --- | ---: |
| `Horizontal` | 1 |
| `MirrorHorizontal` | 2 |
| `Rotate180` | 3 |
| `MirrorVertical` | 4 |
| `MirrorHorizontalAndRotate270Cw` | 5 |
| `Rotate90Cw` | 6 |
| `MirrorHorizontalAndRotate90Cw` | 7 |
| `Rotate270Cw` | 8 |

### `ChromaSubsampling`

| Name | Value | |
| --- | ---: | --- |
| `Yuv444` | 0 | No subsampling. |
| `Yuv422` | 1 | Half the horizontal chroma resolution. |
| `Yuv420` | 2 | Half the horizontal and vertical chroma resolution. |
| `Yuv400` | 3 | Luma only: greyscale. |

### `CompressionType`

For `png()`.

| Name | Value |
| --- | ---: |
| `Default` | 0 |
| `Fast` | 1 |
| `Best` | 2 |

### `FilterType`

The row filter of `png()`.

| Name | Value | |
| --- | ---: | --- |
| `NoFilter` | 0 | |
| `Sub` | 1 | From the previous pixel. |
| `Up` | 2 | From the row above. |
| `Avg` | 3 | From the average of the left and upper pixels. |
| `Paeth` | 4 | From the left, upper and upper-left pixels. |
| `Adaptive` | 5 | Picks one per row. |

### `PngRowFilter`

The filters `losslessCompressPng()` may try.

| Name | Value |
| --- | ---: |
| `None` | 0 |
| `Sub` | 1 |
| `Up` | 2 |
| `Average` | 3 |
| `Paeth` | 4 |

### `JsColorType`

`Metadata.colorType`.

| Name | Value | | Name | Value |
| --- | ---: | --- | --- | ---: |
| `L8` | 0 | | `La16` | 5 |
| `La8` | 1 | | `Rgb16` | 6 |
| `Rgb8` | 2 | | `Rgba16` | 7 |
| `Rgba8` | 3 | | `Rgb32F` | 8 |
| `L16` | 4 | | `Rgba32F` | 9 |

### `Gravity`

Where `composite()` anchors the overlay.

| Name | Value | | Name | Value |
| --- | ---: | --- | --- | ---: |
| `Center` | 0 | | `South` | 5 |
| `North` | 1 | | `SouthWest` | 6 |
| `NorthEast` | 2 | | `West` | 7 |
| `East` | 3 | | `NorthWest` | 8 |
| `SouthEast` | 4 | | | |

### `BlendMode`

Porter-Duff operators and the W3C separable blend modes, as in sharp.

| Value | Name | | Value | Name |
| ---: | --- | --- | ---: | --- |
| 0 | `Over` (default) | | 13 | `Saturate` |
| 1 | `Clear` | | 14 | `Multiply` |
| 2 | `Source` | | 15 | `Screen` |
| 3 | `In` | | 16 | `Overlay` |
| 4 | `Out` | | 17 | `Darken` |
| 5 | `Atop` | | 18 | `Lighten` |
| 6 | `Dest` | | 19 | `ColorDodge` |
| 7 | `DestOver` | | 20 | `ColorBurn` |
| 8 | `DestIn` | | 21 | `HardLight` |
| 9 | `DestOut` | | 22 | `SoftLight` |
| 10 | `DestAtop` | | 23 | `Difference` |
| 11 | `Xor` | | 24 | `Exclusion` |
| 12 | `Add` | | | |
