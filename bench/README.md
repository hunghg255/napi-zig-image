# Benchmarks

Two scripts, both comparing against `@napi-rs/image@1.16.0` and `sharp`:

- `bench.mjs`: a port of upstream's `bench/bench.mjs`. It measures the
  throughput of a whole pipeline (decode, EXIF rotate, resize, encode), with
  as many tasks in flight as there are CPUs, driven by rxjs. Upstream's AVIF
  suite is left out because AVIF is not ported yet. The PNG suite is new.
- `micro.mjs`: the latency of one operation at a time, with no concurrency.
  `resize` and `encode` start from raw RGBA so the decode is not timed again.
  sharp runs with `sharp.concurrency(1)` and `sharp.cache(false)` so that every
  library uses one core per operation.

```sh
npm run build        # or: npx napi-zig build --target linux-x64-gnu (portable)
node bench/bench.mjs # BENCH_DURATION=ms per library (default 10000), BENCH_JSON=out.json
node bench/micro.mjs # BENCH_TIME=ms per measurement (default 2000)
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
| webp: `with-exif.jpg` → rotate → resize(225) → webp(75) | **273 ops/s** | 237 ops/s | 126 ops/s |
| jpeg: `with-exif.jpg` → rotate → resize(225) → jpeg(75) | **688 ops/s** | 355 ops/s | 175 ops/s |
| png: 1024x681 RGBA PNG → fastResize(256) → png | 157 ops/s | **228 ops/s** | 122 ops/s |

### Per operation (`micro.mjs`, `BENCH_TIME=1500`, median)

Inputs are `test/fixtures/un-optimized.png` (1024x681 RGBA) and
`test/fixtures/un-optimized.jpg` (1024x678 RGB).

| Operation | napi-zig-image | @napi-rs/image | sharp | Output size (zig / rs / sharp) |
| --- | ---: | ---: | ---: | --- |
| decode PNG | 8.28 ms | **7.73 ms** | 11.34 ms | |
| decode JPEG | **6.10 ms** | 6.20 ms | 15.23 ms | |
| resize Lanczos3 → 256 (`resize`) | **6.58 ms** | 11.39 ms | 8.06 ms | |
| resize Lanczos3 → 256 (`fastResize`) | 8.20 ms | **7.47 ms** | 8.17 ms | |
| encode PNG (default options) | **38.35 ms** | 43.25 ms | 41.29 ms | 1221756 / 1218839 / 1220643 B |
| encode JPEG q90 | **8.67 ms** | 22.57 ms | 11.07 ms | 182155 / 233156 / 182137 B |
| encode WebP q90 | 77.32 ms | **71.61 ms** | 81.95 ms | 150666 B (all) |
| encode WebP lossless | 272.28 ms | **265.69 ms** | 342.87 ms | 689076 / 689076 / 689410 B |

### Notes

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
