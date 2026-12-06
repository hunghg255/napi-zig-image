# Optimizers

Three functions that make an already encoded file smaller. Each has an
async form, which returns a `Promise<Buffer>`, runs on a worker thread and
takes an `AbortSignal` last, and a `*Sync` form.

```ts
import { losslessCompressPng, pngQuantize, compressJpeg } from '@hunghg255/napi-zig-image'
```

## `losslessCompressPng`

```ts
losslessCompressPng(input: Uint8Array, options?: PNGLosslessOptions | null, signal?: AbortSignal | null): Promise<Buffer>
losslessCompressPngSync(input: Buffer, options?: PNGLosslessOptions | null): Buffer
```

Recompresses a PNG without changing a pixel: a port of oxipng 10.2.1 on
libdeflate, as upstream uses, with byte-identical output. It tries the row
filters, reduces bit depth, colour type and palette where the pixels allow,
and re-encodes the image data. Natively it uses several threads per call;
in WebAssembly, one.

| Option | Default | |
| --- | --- | --- |
| `fixErrors` | `false` | Try to repair decoding errors instead of failing. |
| `force` | `false` | Write the output even when it is not smaller. |
| `filter` | | The [`PngRowFilter`](./types#pngrowfilter)s to try. |
| `bitDepthReduction` | `true` | Reduce the bit depth where possible. |
| `colorTypeReduction` | `true` | Reduce the colour type where possible. |
| `paletteReduction` | `true` | Remove unused and duplicate palette entries. |
| `grayscaleReduction` | `true` | Store grey RGB images as greyscale. |
| `idatRecoding` | `true` | Re-encode the image data (always done after a reduction). |
| `strip` | `false` | Remove every non-critical chunk. |

```ts
const optimized = await losslessCompressPng(png, { strip: true })
```

## `pngQuantize`

```ts
pngQuantize(input: Uint8Array, options?: PngQuantOptions | null, signal?: AbortSignal | null): Promise<Buffer>
pngQuantizeSync(input: Uint8Array, options?: PngQuantOptions | null): Buffer
```

Reduces a PNG to a palette of at most 256 colours, with dithering, then
compresses it as `losslessCompressPng` does. A port of upstream's own
quantizer (OkLab median cut, k-means, split / merge refinement, dithered
remap) with byte-identical output; on x86-64 it runs AVX2 or AVX-512 code
when the CPU has it.

| Option | Default | |
| --- | --- | --- |
| `minQuality` | `70` | Fail rather than go below this quality (0-100). |
| `maxQuality` | `99` | The quality to aim for; it sets the palette size. |
| `speed` | `5` | 1-10: faster is lower quality. |
| `posterization` | | Least significant bits to ignore, for 15-bit or VGA palettes. |
| `colors` | | An exact palette size, 1-256, instead of the one `maxQuality` gives. |
| `mergeDown` | `false` | Merge near-duplicate entries while quality stays above `minQuality + 2`. |
| `useZopfli` | `false` | Not available: zopfli is not built in (upstream needs a cargo feature for it); `true` is an error. |

```ts
const small = await pngQuantize(png, { maxQuality: 80, speed: 4 })
```

## `compressJpeg`

```ts
compressJpeg(input: Uint8Array, options?: JpegCompressOptions | null, signal?: AbortSignal | null): Promise<Buffer>
compressJpegSync(input: Uint8Array, options?: JpegCompressOptions | null): Buffer
```

Without a quality (or with 100), a lossless mozjpeg transcode: the same
image in better-optimised Huffman tables and progressive scans, byte-identical
to upstream. With a quality below 100 it re-encodes, here with mozjpeg's
maximum-compression profile and trellis quantisation (upstream: image-rs'
baseline encoder), which gives files about 36% smaller at quality 75.

| Option | Default | |
| --- | --- | --- |
| `quality` | `100` | Below 100, re-encode at this quality. |
| `optimizeScans` | `true` | mozjpeg's scan optimisation: smaller progressive files. |

```ts
const lossless = await compressJpeg(jpeg)
const lossy = await compressJpeg(jpeg, { quality: 75 })
```

## Timings

On the 1024×681 PNG fixture (and its JPEG), against @napi-rs/image and
sharp's nearest equivalents; see [Benchmarks](../benchmarks#optimizers).

<BenchChart set="optimizers" />
