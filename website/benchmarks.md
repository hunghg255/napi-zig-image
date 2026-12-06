# Benchmarks

napi-zig-image against [`@napi-rs/image`](https://github.com/Brooooooklyn/Image)
1.16.0 and [sharp](https://sharp.pixelplumbing.com), natively, and against
upstream's WebAssembly build. The scripts are in the repository's `bench/`
directory; `bench/README.md` has every number and how to reproduce them.

::: warning Read these as ranges
The numbers come from a shared 4-vCPU Linux x64 cloud VM (an Intel Xeon at
2.3 GHz with AVX-512, Node 22), and they are noisy: two runs of the same
measurement often differ by 10-20%. Treat differences under about 15% as
ties. The napi-zig-image binary was the portable `linux-x64-gnu` one, which
picks its SIMD level at run time, as the prebuilt @napi-rs/image and sharp
binaries do.
:::

## Pipeline throughput

`bench.mjs`, a port of upstream's own benchmark: a whole pipeline (decode,
EXIF rotate, resize, encode) with four tasks in flight, for 4 seconds per
library. The inputs are `with-exif.jpg` and, for PNG, a 1024×681 RGBA
file.

<BenchChart set="throughput" />

The JPEG pipeline is where the port differs most: it encodes with mozjpeg
(`JCP_FASTEST` profile, optimised Huffman tables) where upstream uses
image-rs' pure-Rust baseline encoder, and its files are about 20% smaller at
the same quality. AVIF is libaom on both sides, so the two are level.

## Per operation

`micro.mjs`: the median latency of one operation at a time, no
concurrency. Resize and encode start from raw RGBA, so the decode is not
counted twice. sharp runs with `sharp.concurrency(1)` and
`sharp.cache(false)`, so every library uses one core per operation. Inputs:
`un-optimized.png` (1024×681 RGBA) and `un-optimized.jpg` (1024×678 RGB);
the AVIF, TIFF and BMP inputs are that PNG encoded by @napi-rs/image.

<BenchChart set="micro" />

<details>
<summary>As a table, with output sizes</summary>

| Operation | napi-zig-image | @napi-rs/image | sharp | Output size (zig / rs / sharp) |
| --- | ---: | ---: | ---: | --- |
| decode PNG | **4.62 ms** | 5.49 ms | 8.92 ms | |
| decode JPEG | **3.77 ms** | 4.40 ms | 12.27 ms | |
| resize Lanczos3 → 256 (`resize`) | **3.94 ms** | 9.03 ms | 7.62 ms | |
| resize Lanczos3 → 256 (`fastResize`) | 2.96 ms | 3.07 ms | 7.07 ms | |
| encode PNG (default options) | **29.88 ms** | 36.63 ms | 35.39 ms | 1222088 / 1218839 / 1220643 B |
| encode JPEG q90 | **7.63 ms** | 17.51 ms | 9.07 ms | 182155 / 233156 / 182137 B |
| encode WebP q90 | 70.27 ms | 59.80 ms | 79.69 ms | 150666 B (all) |
| encode WebP lossless | 241.25 ms | 220.23 ms | 282.73 ms | 689076 / 689076 / 689410 B |
| encode AVIF (q80, speed 5, 4:4:4) | 1168.90 ms | 1092.55 ms | 4129.07 ms | 154047 / 153913 / 122565 B |
| decode AVIF | 37.81 ms | 37.40 ms | 51.51 ms | |
| encode TIFF | 1.09 ms | 0.97 ms | 5.18 ms (LZW) | 2789614 / 2789614 / 132336 B |
| decode TIFF | **1.09 ms** | 1.34 ms | 2.22 ms | |
| encode BMP | **1.17 ms** | 1.65 ms | | 2789498 B (both) |
| decode BMP | **1.68 ms** | 2.09 ms | | |
| decode JXL (lossy, distance 1) | **10.88 ms** | 19.60 ms | | |
| decode JXL (lossless) | **40.50 ms** | 123.90 ms | | |
| `fromSvg(debian).rawPixels()` | **6.60 ms** | 17.20 ms | 15.15 ms | |
| `fromSvg(debian).png()` | 29.80 ms | 33.92 ms | 25.88 ms | 78143 / 54937 / 83233 B |

sharp's prebuilt libvips has no BMP and no JPEG XL support. The JXL rows
and `fromSvg(debian).rawPixels()` were measured again after the
performance round (zig and rs columns from the same run). The PNG, JPEG,
TIFF and BMP decode and TIFF and BMP encode rows were measured again after
the allocator started keeping a few freed image-sized blocks for the next
calls (fewer page faults; medians of three runs, zig and rs columns from
the same runs).

</details>

- **WebP** is libwebp on both sides with the same settings: the files are
  byte-identical and the timings differ by noise and build flags.
- **resize** is byte-identical to upstream and faster thanks to a
  vectorised vertical pass; **fastResize** replicates fast_image_resize's
  fixed-point convolution exactly.
- **PNG encoding** is libdeflate level 6 (upstream: miniz_oxide level 6),
  with a matcher tweak that halves the cost of long flat runs.
- **JPEG XL** is libjxl 0.13 here and jxl-rs upstream, which decodes lossy
  files 15-40% faster.
- **SVG** rendering (lunasvg + plutovg) is slightly faster than resvg; the
  PNG is larger because plutovg's anti-aliased edges have more distinct
  values.

## Optimizers

`losslessCompressPng` and `pngQuantize` use several threads per call on
both napi-zig-image and @napi-rs/image. sharp's rows are its nearest
one-thread equivalents: a zlib level 9 re-encode, libimagequant
(`palette: true`) and a lossy mozjpeg re-encode; it has no lossless JPEG
transcode.

<BenchChart set="optimizers" />

| Operation | Output size (zig / rs / sharp) |
| --- | --- |
| `losslessCompressPng` | 893539 / 893539 / 1024318 B |
| `pngQuantize` (defaults) | 288650 / 288650 / 314832 B |
| `pngQuantize` `maxQuality: 75` | 262547 / 262547 / 315675 B |
| `compressJpeg` (lossless) | 186301 / 186301 B |
| `compressJpeg` `quality: 75` | 65613 / 102088 / 65603 B |

`compressJpeg` with a quality is slower here on purpose: mozjpeg's
maximum-compression profile with trellis quantisation, for files about 36%
smaller than upstream's at quality 75.

## WebAssembly

`bench/wasm.mjs`, in Node.js: this package's `wasm32-wasi-threads` build
against upstream's `@napi-rs/image-wasm32-wasi`, with the native build for
reference. Each row is the median latency of one async call at a time.

<BenchChart set="wasm" />

| | napi-zig-image (wasm) | @napi-rs/image-wasm32-wasi | napi-zig-image (native) |
| --- | ---: | ---: | ---: |
| throughput: JPEG → resize(256) → WebP q75, 4 in flight | **157.4 ops/s** | 108.0 ops/s | 394.3 ops/s |

- This build has SIMD128 on (libwebp, Highway / libjxl, the Zig `@Vector`
  kernels such as `resize`); upstream's is built without it. libaom,
  mozjpeg and libdeflate have no wasm SIMD and run their C code.
- JPEG decoding is mozjpeg's C IDCT here (its SIMD is x86 and Arm only) and
  zune-jpeg upstream, which is faster on wasm. PNG decoding is slower too.
- `losslessCompressPng` and `pngQuantize` use one thread per call on wasm;
  natively they use every core.

## Binary size

<BenchChart set="size" />

The native addon is 9-13 MB depending on the target (upstream: about
22 MB). libaom, the AV1 encoder and decoder with its SIMD, is 5.5-7.8 MB of
it. The portable x86-64 binary carries the hot Zig kernels three times
(baseline, AVX2, AVX-512), which costs about 570 KB.
