# Benchmarks

Two scripts, both comparing against `@napi-rs/image@1.16.0` and `sharp`:

- `bench.mjs`: a port of upstream's `bench/bench.mjs`. It measures the
  throughput of a whole pipeline (decode, EXIF rotate, resize, encode), with
  as many tasks in flight as there are CPUs, driven by rxjs. The PNG suite is
  new.
- `micro.mjs`: the latency of one operation at a time, with no concurrency.
  `resize` and `encode` start from raw RGBA so the decode is not timed again.
  sharp runs with `sharp.concurrency(1)` and `sharp.cache(false)` so that every
  library uses one core per operation.

```sh
npm run build        # or: npx napi-zig build --target linux-x64-gnu (portable)
node bench/bench.mjs # BENCH_DURATION=ms per library (default 10000), BENCH_JSON=out.json
node bench/micro.mjs # BENCH_TIME=ms per measurement (default 2000), BENCH_FILTER=regex
```

## Results

> **Caveat:** these numbers come from a shared 4-vCPU Linux x64 cloud VM
> (Node 22) and they are noisy. Two runs of the same measurement often differ
> by 10-20%, and sometimes by more. Treat differences under about 15% as
> ties. The napi-zig-image binary was the portable one
> (`--target linux-x64-gnu`, baseline x86-64: SSE2 only for the Zig code; the
> vendored C libraries still choose their SIMD paths at run time). The
> prebuilt `@napi-rs/image` and sharp binaries use run-time CPU dispatch
> (fast_image_resize uses AVX2, for example).

### Throughput (`bench.mjs`, `BENCH_DURATION=4000`, 4 tasks in flight)

| Suite | napi-zig-image | @napi-rs/image | sharp |
| --- | ---: | ---: | ---: |
| webp: `with-exif.jpg` → rotate → resize(225) → webp(75) | **245 ops/s** | 225 ops/s | 125 ops/s |
| jpeg: `with-exif.jpg` → rotate → resize(225) → jpeg(75) | **679 ops/s** | 333 ops/s | 162 ops/s |
| avif: `with-exif.jpg` → rotate → resize(225) → avif(q70, 4:2:0) | 9 ops/s | **12 ops/s** | 6 ops/s |
| png: 1024x681 RGBA PNG → fastResize(256) → png | 190 ops/s | **279 ops/s** | 124 ops/s |

### Per operation (`micro.mjs`, `BENCH_TIME=1500`, median)

Inputs are `test/fixtures/un-optimized.png` (1024x681 RGBA) and
`test/fixtures/un-optimized.jpg` (1024x678 RGB). The AVIF, TIFF and BMP
inputs are that PNG encoded by `@napi-rs/image` with default options.

| Operation | napi-zig-image | @napi-rs/image | sharp | Output size (zig / rs / sharp) |
| --- | ---: | ---: | ---: | --- |
| decode PNG | 8.28 ms | 8.20 ms | 13.11 ms | |
| decode JPEG | **6.22 ms** | 6.73 ms | 17.80 ms | |
| resize Lanczos3 → 256 (`resize`) | **6.98 ms** | 11.41 ms | 8.71 ms | |
| resize Lanczos3 → 256 (`fastResize`) | 7.54 ms | **4.52 ms** | 11.37 ms | |
| encode PNG (default options) | 42.91 ms | 43.88 ms | 43.59 ms | 1221756 / 1218839 / 1220643 B |
| encode JPEG q90 | **8.81 ms** | 22.55 ms | 11.40 ms | 182155 / 233156 / 182137 B |
| encode WebP q90 | 77.29 ms | 83.83 ms | 90.09 ms | 150666 B (all) |
| encode WebP lossless | 346.99 ms | **284.60 ms** | 376.50 ms | 689076 / 689076 / 689410 B |
| encode AVIF (default options: q80, speed 5, 4:4:4) | 1252.58 ms | 1347.87 ms | 4812.81 ms | 122214 / 153913 / 122565 B |
| decode AVIF | 44.01 ms | 41.09 ms | 60.01 ms | |
| encode TIFF | 2.11 ms | **1.46 ms** | 7.42 ms (LZW) | 2789614 / 2789614 / 132336 B |
| decode TIFF | 2.84 ms | **1.98 ms** | 3.23 ms | |
| encode BMP | 2.78 ms | 2.56 ms | (no BMP) | 2789498 B (both) |
| decode BMP | 4.94 ms | **3.46 ms** | (no BMP) | |
| decode JXL (lossy, distance 1)¹ | 26.62 ms | **18.58 ms** | (no JXL) | |
| decode JXL (lossless)¹ | **126.62 ms** | 135.34 ms | (no JXL) | |

¹ Measured later, on the portable `linux-x64-gnu` build, with
`BENCH_TIME=3000` (the machine was faster then: decode PNG took 6.59 /
5.71 / 9.58 ms). The inputs are `bench/un-optimized-d1.jxl` and
`bench/un-optimized-lossless.jxl`, the PNG fixture encoded by libjxl 0.7's
encoder at effort 7. sharp's prebuilt libvips has no JPEG XL support.

### SVG (`micro.mjs`, `BENCH_TIME=1500`, median)

`test/fixtures/input-debian.svg` rendered at 1600x1600 (upstream's
power-of-two upscale; sharp gets the matching density). `fromSvg()` itself
is synchronous on both sides; the timed promise is the `rawPixels()` /
`png()` that follows.

| Operation | napi-zig-image | @napi-rs/image | sharp (librsvg) | Output size (zig / rs / sharp) |
| --- | ---: | ---: | ---: | --- |
| `fromSvg(svg).rawPixels()` | 17.23 ms | 19.67 ms | **13.56 ms** | 10240000 B (all) |
| `fromSvg(svg).png()` | 47.51 ms | 32.27 ms | **24.36 ms** | 78454 / 54937 / 83233 B |

Rendering (lunasvg + plutovg) is slightly faster than resvg. The `png()`
row is slower because of this port's PNG encoder on a large, mostly
transparent image (about 30 ms against upstream's 15 ms for the same
pixels), not the rendering; and plutovg's anti-aliased edges have more
distinct values than tiny-skia's, so the PNG is larger (upstream's own
pixels encode to 53175 B here).

### Optimizers (`micro.mjs`, `BENCH_TIME=1500`, median)

Same inputs. `losslessCompressPng` and `pngQuantize` use several threads on
both napi-zig-image and `@napi-rs/image` (oxipng's filter trials, the
quantizer's sharded passes). sharp's rows are its nearest one-thread
equivalents: a zlib level 9 re-encode with adaptive filtering, libimagequant
(`palette: true`), and a lossy mozjpeg re-encode. sharp has no lossless JPEG
transcode.

| Operation | napi-zig-image | @napi-rs/image | sharp | Output size (zig / rs / sharp) |
| --- | ---: | ---: | ---: | --- |
| `losslessCompressPng` | 359.81 ms | 454.63 ms | **338.56 ms** | 893539 / 893539 / 1024318 B |
| `pngQuantize` (defaults) | 1387.09 ms | 1374.63 ms | **774.22 ms** | 288650 / 288650 / 314832 B |
| `pngQuantize` `maxQuality: 75` | 1087.42 ms | 1246.12 ms | **792.44 ms** | 262547 / 262547 / 315675 B |
| `compressJpeg` (lossless) | 67.80 ms | **64.30 ms** | | 186301 / 186301 B |
| `compressJpeg` `quality: 75` | 54.08 ms | **22.42 ms** | 77.34 ms | 65613 / 102088 / 65603 B |

### Notes

- **AVIF** is libaom on both sides, 3.15 here and 3.11 upstream (with libavif
  1.4 against 1.0). At the same settings the newer libaom spends about the
  same time per image and writes files about 20% smaller; with four images
  in flight, each using every core, it is slower (9 against 12 ops/s).
  Decoding is libaom here and dav1d upstream; the pixels are identical.
- **JPEG XL** is libjxl 0.13 here (one thread, SSE2/SSE4/AVX2 picked at
  run time) and jxl-rs upstream. The lossless (modular) file decodes about
  as fast; the lossy (VarDCT) one is about 40% slower here. The pixels are
  identical for the lossless file and within 1 level for the lossy one.
- **TIFF and BMP** here are uncompressed 2.8 MB files: the time is mostly
  memory traffic (allocating, filling and copying the image out to a
  `Buffer`), and this port is up to about 1.5 ms slower. The encoded bytes are
  identical to upstream's.

- **JPEG encode**: upstream encodes with image-rs' pure-Rust baseline
  encoder. This port uses mozjpeg with the `JCP_FASTEST` profile (no trellis
  quantisation, Huffman tables optimised). That is why it is faster and the
  output is about 22% smaller at the same quality number. Its output is not
  byte-identical to upstream's.
- **JPEG decode**: libjpeg (mozjpeg) here and zune-jpeg upstream. Pixels
  differ by a few levels (IDCT and chroma upsampling).
- **WebP** uses libwebp on both sides with the same settings, so the outputs
  are byte-identical. The timings differ only by noise and build flags.
- **fastResize** replicates fast_image_resize's fixed-point convolution
  exactly, with output byte-identical to upstream. It is written in portable
  Zig `@Vector` code. Upstream picks AVX2 at run time, while the portable
  build here targets baseline x86-64. A host build (`npm run build`, native
  CPU) narrows the gap but does not close it (about 6.5 ms against 4.2 ms in
  one run). Runtime CPU dispatch is on the TODO list.
- **resize** (image-rs' filter path) is byte-identical to upstream and is
  faster thanks to the vectorised vertical pass.
- **losslessCompressPng** is a port of oxipng 10.2.1 on libdeflate, as
  upstream uses. Its output is byte-identical to upstream for every option
  set in the parity tests.
- **pngQuantize** is a port of upstream's own quantizer (OkLab median cut,
  k-means, split/merge refinement, dithered remap) and its output is
  byte-identical. Upstream picks AVX2 or AVX-512 kernels at run time; the
  portable build here has SSE2 only. A host build (`npm run build`) is
  faster than upstream (about 1090 ms against 1260 ms in one run of the
  defaults row).
- **compressJpeg** without a quality (or with quality 100) is the same
  mozjpeg lossless transcode as upstream, with byte-identical output. With a
  quality below 100, upstream re-encodes with image-rs' baseline encoder;
  this port uses mozjpeg with its default (maximum compression) profile, with
  trellis quantisation. It is slower but its output is about 36% smaller at
  quality 75 and close to sharp's mozjpeg output.

## WebAssembly (`wasm.mjs`)

`bench/wasm.mjs` compares the WebAssembly builds in Node.js: this
package's `wasm32-wasi-threads` build (`npm run build:wasm`) and upstream's
`@napi-rs/image-wasm32-wasi@1.16.0` (a dev dependency), with this
package's native binary for reference. Each row is the median latency of
one async call at a time (the work runs on a wasm thread of each build's
pool); the last row is throughput with 4 pipelines in flight.

```sh
npm run build:wasm
node --no-warnings bench/wasm.mjs   # BENCH_TIME=ms per measurement (default 2000), BENCH_FILTER=regex
```

Same machine and caveats as above (4 vCPUs, Node 22.23, `BENCH_TIME=1500`).
The AVIF input is the PNG fixture encoded by this package (q70, speed 8),
the WebP input the same at q90.

| Operation | napi-zig-image (wasm) | @napi-rs/image-wasm32-wasi | napi-zig-image (native) |
| --- | ---: | ---: | ---: |
| decode PNG | 14.14 ms | **10.16 ms** | 6.74 ms |
| decode JPEG | 14.16 ms | **8.54 ms** | 5.27 ms |
| decode WebP | **24.35 ms** | 63.42 ms | 11.33 ms |
| decode AVIF | **89.63 ms** | 122.25 ms | 28.84 ms |
| resize Lanczos3 to 256 | **21.78 ms** | 27.12 ms | 4.67 ms |
| encode PNG | **43.05 ms** | 68.65 ms | 46.61 ms |
| encode JPEG q90 | **20.31 ms** | 47.62 ms | 7.72 ms |
| encode WebP q90 | 202.95 ms | 213.53 ms | 66.89 ms |
| encode AVIF q70 speed 8 | 707.10 ms | 755.96 ms | 210.31 ms |
| `fromSvg` (Debian logo, 1600x1600) to PNG | 82.07 ms | **65.85 ms** | 49.29 ms |
| `losslessCompressPng` | 747.90 ms | 777.06 ms | 281.50 ms |
| throughput: JPEG → resize(256) → WebP q75, 4 in flight | 67.4 ops/s | 63.6 ops/s | 102.7 ops/s |

- The wasm build has SIMD128 on (libwebp, Highway / libjxl, the Zig
  `@Vector` kernels such as `resize`); upstream's is built without it.
  libaom, mozjpeg and libdeflate have no wasm SIMD and run their C code.
- **JPEG decode** is mozjpeg's C IDCT here (its SIMD is x86 / Arm only) and
  zune-jpeg upstream, which is faster on wasm. **PNG decode** is slower
  too; the native build is on par with upstream.
- `losslessCompressPng` (and `pngQuantize`) use one thread per call on
  wasm (a wasm thread is a JS worker; the pool's threads run the calls);
  natively they use every core.
- Binary size: 7.7 MB (2.2 MB gzipped) here against 12.2 MB (4.2 MB
  gzipped) upstream.
