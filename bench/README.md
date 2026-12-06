# Benchmarks

Two scripts, both comparing against `@napi-rs/image@1.16.0` and `sharp`
(and `svg.mjs` and `svg-fidelity.mjs`, the SVG rendering speed and
fidelity comparisons, below):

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
> (`--target linux-x64-gnu`): baseline x86-64, with the hot Zig kernels also
> built for x86-64-v3 and x86-64-v4 and picked at run time (this VM, an
> Intel Xeon at 2.3 GHz, has AVX-512, so v4 ran); the vendored C libraries
> choose their own SIMD paths at run time. The prebuilt `@napi-rs/image` and
> sharp binaries use run-time CPU dispatch too (fast_image_resize uses AVX2,
> for example).

### Throughput (`bench.mjs`, `BENCH_DURATION=4000`, 4 tasks in flight)

| Suite | napi-zig-image | @napi-rs/image | sharp |
| --- | ---: | ---: | ---: |
| webp: `with-exif.jpg` → rotate → resize(225) → webp(75) | **337 ops/s** | 251 ops/s | 134 ops/s |
| jpeg: `with-exif.jpg` → rotate → resize(225) → jpeg(75) | **833 ops/s** | 389 ops/s | 214 ops/s |
| avif: `with-exif.jpg` → rotate → resize(225) → avif(q70, 4:2:0) | 16 ops/s | 16 ops/s | 8 ops/s |
| png: 1024x681 RGBA PNG → fastResize(256) → png | **467 ops/s** | 362 ops/s | 158 ops/s |

### Per operation (`micro.mjs`, `BENCH_TIME=1500`, median)

Inputs are `test/fixtures/un-optimized.png` (1024x681 RGBA) and
`test/fixtures/un-optimized.jpg` (1024x678 RGB). The AVIF, TIFF and BMP
inputs are that PNG encoded by `@napi-rs/image` with default options.

| Operation | napi-zig-image | @napi-rs/image | sharp | Output size (zig / rs / sharp) |
| --- | ---: | ---: | ---: | --- |
| decode PNG² | **4.62 ms** | 5.49 ms | 8.92 ms | |
| decode JPEG² | **3.77 ms** | 4.40 ms | 12.27 ms | |
| resize Lanczos3 → 256 (`resize`) | **3.48 ms** | 8.71 ms | 6.88 ms | |
| resize Lanczos3 → 256 (`fastResize`) | **2.09 ms** | 2.98 ms | 7.19 ms | |
| encode PNG (default options) | **29.92 ms** | 34.73 ms | 33.55 ms | 1222088 / 1218839 / 1220643 B |
| encode JPEG q90 | **6.82 ms** | 21.33 ms | 10.09 ms | 182155 / 233156 / 182137 B |
| encode WebP q90 | 68.10 ms | 70.92 ms | 71.75 ms | 150666 B (all) |
| encode WebP lossless | 235.81 ms | 234.18 ms | 306.53 ms | 689076 / 689076 / 689410 B |
| encode AVIF (default options: q80, speed 5, 4:4:4) | 1027.99 ms | 1056.83 ms | 4093.15 ms | 154047 / 153913 / 122565 B |
| decode AVIF | 38.05 ms | 35.14 ms | 48.93 ms | |
| encode TIFF² | 1.09 ms | 0.97 ms | 5.18 ms (LZW) | 2789614 / 2789614 / 132336 B |
| decode TIFF² | **1.09 ms** | 1.34 ms | 2.22 ms | |
| encode BMP² | **1.17 ms** | 1.65 ms | (no BMP) | 2789498 B (both) |
| decode BMP² | **1.68 ms** | 2.09 ms | (no BMP) | |
| encode ICO (256x170, PNG entry) | 0.44 ms | 0.46 ms | (no ICO) | 84919 B (both) |
| decode JXL (lossy, distance 1)¹ | **10.21 ms** | 17.86 ms | (no JXL) | |
| decode JXL (lossless)¹ | **39.51 ms** | 122.31 ms | (no JXL) | |

¹ The inputs are `bench/un-optimized-d1.jxl` and
`bench/un-optimized-lossless.jxl`, the PNG fixture encoded by libjxl 0.7's
encoder at effort 7. sharp's prebuilt libvips has no JPEG XL support.
libjxl decodes on a pool of up to 8 threads here (one decode at a time);
jxl-rs decodes on one.

² Measured again after the large-block cache (next section): the median
of three `BENCH_FILTER='TIFF|BMP|decode PNG|decode JPEG'` runs for the
napi-zig-image and @napi-rs/image columns; sharp's from three full runs.

### Before / after the large-block cache

Encoding a 2.8 MB TIFF or BMP was slower than upstream because of page
faults, not the encoders: the source copy (`fromRgbaPixels`), the result
handed to JS and the decoded pixels are blocks of the image's size, V8
frees them in bursts when it collects the `Transformer`s and `Buffer`s,
and glibc gives the free top of its heaps back to the kernel (`brk`,
`MADV_DONTNEED`) past its trim threshold, so the next calls fault every
page in again (about 700 faults per 2.8 MB block). The allocator now keeps
up to 8 freed blocks of 256 KB or more (32 MB at most, the oldest freed
first; Linux only) for the next allocations of about the same size; blocks
glibc mapped on their own still go back to `free`, so that its mmap
threshold adapts as before. malloc's own settings are left alone. The BMP
encoder also writes its pixel rows straight into the output, sized up
front, instead of appending pixel by pixel (that is most of its gain on
WebAssembly, where the cache is off: 2.6 → 1.5 ms per encode, upstream's
wasm build 3.9 ms). Outputs are byte-identical to before.

Page faults (`process.resourceUsage().minorPageFault`) and median time
per call, one call at a time, each case in its own process (400 calls
after a warm-up), median of three processes; the same binaries as above,
"before" being commit 5604d73:

| Operation | before | after | @napi-rs/image |
| --- | ---: | ---: | ---: |
| encode TIFF (`fromRgbaPixels(..).tiff()`) | 676, 2.03 ms | **84, 1.14 ms** | 446, 2.11 ms |
| encode BMP (`fromRgbaPixels(..).bmp()`) | 980, 2.71 ms | **98, 1.62 ms** | 496, 2.57 ms |
| `fromRgbaPixels(..).rawPixels()` | 980, 2.33 ms | **89, 1.14 ms** | 426, 1.98 ms |
| decode PNG (`rawPixels()`) | 929, 6.14 ms | **215, 4.77 ms** | 736, 6.96 ms |
| decode JPEG | 718, 4.98 ms | **106, 3.77 ms** | 563, 5.61 ms |
| decode TIFF | 278, 1.16 ms | 46, 1.27 ms | 662, 2.35 ms |
| decode BMP | 803, 3.26 ms | 475, 2.88 ms | 735, 3.69 ms |
| encode PNG | 862, 27.83 ms | 112, 26.97 ms | 311, 34.16 ms |
| resize Lanczos3 → 256 | 385, 3.25 ms | 387, 3.25 ms | 526, 8.84 ms |
| encode JPEG q90 | 399, 6.32 ms | 398, 6.32 ms | 606, 17.95 ms |

In `micro.mjs` (three full runs each, medians), before → after: encode
TIFF 1.75 → 0.96 ms (upstream 1.26), encode BMP 2.10 → 1.30 ms (1.96),
decode PNG 6.59 → 4.81 ms (5.76); the other rows are unchanged within the
noise except decode TIFF and BMP, which fault far less but are not faster:
1.02 → 1.36 ms and 1.42 → 1.77 ms in the full runs, 1.32 → 1.09 ms and
1.54 → 1.68 ms in the filtered ones (still ahead of upstream). Writing a
decoded image into a reused, cache-cold block costs about what faulting in
fresh, just-zeroed pages did. A process keeps at most 32 MB in the cache after its last call; peak
RSS in these runs did not change.

### Before / after the performance pass on the codecs and WebAssembly

Commit 7542ba1 ("before") against this round ("after"), both portable
`linux-x64-gnu` binaries, measured back to back, twice, on the same VM;
the medians are averaged. The upstream column comes from the "after" runs.
Outputs that were byte-identical to upstream still are; ICO and PNG with
`CompressionType.Fast` now are too.

| Operation | before | after | @napi-rs/image |
| --- | ---: | ---: | ---: |
| decode JXL (lossy, d1) | 22.67 ms | **10.88 ms** | 19.60 ms |
| decode JXL (lossless) | 129.67 ms | **40.47 ms** | 123.87 ms |
| encode ICO (256x170) | 1.16 ms, 77475 B | **0.48 ms**, 84919 B | 0.43 ms, 84919 B |
| `pngSync({ compressionType: Fast })` (256x170, `pngSync` loop) | 0.96 ms | **0.31 ms** | 0.31 ms |
| `pngQuantize` (defaults) | 651.6 ms | 582.3 ms | 912.4 ms |
| `pngQuantize` `maxQuality: 75` | 576.3 ms | 558.0 ms | 826.4 ms |
| encode TIFF | 1.76 ms | 1.66 ms | 1.06 ms |
| encode BMP | 2.37 ms | 2.06 ms | 1.82 ms |
| decode TIFF | 1.26 ms | 1.19 ms | 1.40 ms |
| decode BMP | 1.51 ms | 1.48 ms | 2.52 ms |
| decode PNG | 6.35 ms | 6.60 ms | 6.48 ms |
| decode JPEG | 4.85 ms | 5.04 ms | 5.25 ms |
| bench.mjs png suite | 463 ops/s | 467 ops/s | 362 ops/s |

The PNG and JPEG decode, quantizer, TIFF and BMP differences are within
the noise; the native changes of this round are the JXL thread pool and
fdeflate. TIFF and BMP encodes stayed behind upstream by about 0.3-0.6
ms: the time was mostly page faults of the 2.8 MB input copy and output
(`process.resourceUsage().minorPageFault`: about 850 per encode here, 250
upstream), which depend on how glibc's malloc trims and reuses its arenas
for each library's allocation pattern, not on the encoder (fixed since by
the large-block cache, above). The linux-x64
binary grew from 14,235,832 to 14,389,128 bytes (+153 KB, mostly the C
codecs at `-O3`).

### Before / after the run-time SIMD dispatch round

Both builds are portable `linux-x64-gnu` binaries, measured back to back on
the same VM. "Before" is the build before this round (commit 9f113bd).
The upstream column comes from the "after" run.

| Operation | before | after | @napi-rs/image |
| --- | ---: | ---: | ---: |
| `fastResize` 1024x681 RGBA → 256 | 9.16 ms | **2.96 ms** | 3.07 ms |
| `resize` Lanczos3 → 256 | 6.59 ms | **3.94 ms** | 9.03 ms |
| encode PNG (default options) | 36.41 ms | **29.88 ms** | 36.63 ms |
| `fromSvg(debian).png()` | 43.04 ms | **29.80 ms** | 33.92 ms |
| `pngQuantize` (defaults) | 868.69 ms | **654.93 ms** | 917.03 ms |
| `pngQuantize` `maxQuality: 75` | 798.00 ms | **621.85 ms** | 951.09 ms |
| `blur(3)` (`rawPixelsSync`) | 29.63 ms | **10.79 ms** | 24.06 ms |
| `unsharpen(2, 5)` (`rawPixelsSync`) | 85.51 ms | **24.48 ms** | 36.54 ms |
| decode TIFF | 2.65 ms | **1.41 ms** | 1.75 ms |
| decode BMP | 4.33 ms | **1.86 ms** | 3.37 ms |
| encode AVIF (default options) | 913.71 ms, 122214 B | 1168.90 ms, 154047 B | 1092.55 ms, 153913 B |
| decode JXL (lossy) | 22.66 ms | 23.71 ms | 20.23 ms |
| bench.mjs png suite | 305 ops/s | **448 ops/s** | 308 ops/s |
| bench.mjs avif suite | 11 ops/s | 15 ops/s | 16 ops/s |

The AVIF row changed because the encoder now uses upstream's SSIM tune
(see the notes). On one thread the new setting is slightly faster; with
four threads per encode the "iq" tune was faster. The linux-x64 binary grew
from 12,596,624 to 13,164,480 bytes (+568 KB), for the x86-64-v3 and v4
copies of the kernels, most of it the quantizer. The arm64 binaries are
unchanged (+3 KB).

### SVG (`micro.mjs`, `BENCH_TIME=1500`, median)

`test/fixtures/input-debian.svg` rendered at 1600x1600 (upstream's
power-of-two upscale; sharp gets the matching density). `fromSvg()` itself
is synchronous on both sides; the timed promise is the `rawPixels()` /
`png()` that follows.

| Operation | napi-zig-image | @napi-rs/image | sharp (librsvg) | Output size (zig / rs / sharp) |
| --- | ---: | ---: | ---: | --- |
| `fromSvg(svg).rawPixels()` | 15.10 ms | 24.45 ms | 15.15 ms | 10240000 B (all) |
| `fromSvg(svg).png()` | 29.80 ms | 33.92 ms | 25.88 ms | 78143 / 54937 / 83233 B |

Rendering (lunasvg + plutovg) is slightly faster than resvg. plutovg's
anti-aliased edges have more distinct values than tiny-skia's, so the PNG
is larger (upstream's own pixels encode to about 53 KB here).

Text is laid out the way usvg lays it out (HarfBuzz shaping); that costs
about as much as upstream's layout (1-2 ms for 15 lines of text). Glyphs
used to be the slow part (FreeType's rasterizer kept a band's cells in
sorted lists and split the band when a line of text overflowed its pool);
see `svg.mjs` below for the current numbers.

### SVG rendering (`svg.mjs`, `BENCH_TIME=2000`, median)

`bench/svg.mjs` times one `Transformer.fromSvg(svg).rawPixelsSync()` (or
`.pngSync()`) at a time on synthetic pages, natively or, with `--wasm`, the
async calls of the WebAssembly builds. `SVG_LOGOS=<dir>` adds the
google-meet logo (a 1000x1000 blur) and a pass over a logo corpus,
`RESVG_TESTS=<dir>` passes over resvg's test directories.

```sh
node bench/svg.mjs          # BENCH_TIME, BENCH_FILTER=regex, BENCH_ADDON=<a .node to measure instead>
node bench/svg.mjs --wasm   # BENCH_ADDON=<a napi-zig-image.wasm32-wasi-threads.cjs>
```

"Before" is 7542ba1, "after" the rasterizer, blending, filter and
conversion work of the SVG performance round (every file of resvg's test
suite and of the icons corpus renders to the same bytes as before). The
upstream column is from the "after" run; it moved by up to 15% between
runs.

| Case (native, portable linux-x64 binary) | before | after | @napi-rs/image |
| --- | ---: | ---: | ---: |
| Debian logo (1600x1600) `.png()` | 19.81 ms | 19.33 ms | 28.03 ms |
| Debian logo (1600x1600) raw | 9.38 ms | 6.60 ms | 17.16 ms |
| text page: 15 lines of 14 px (1600x1200) | 73.75 ms | **10.19 ms** | 26.95 ms |
| text page: mixed styles (1600x1200) | 67.39 ms | **14.96 ms** | 67.81 ms |
| large canvas: 300 shapes (4000x3000) | 164.35 ms | 151.90 ms | 298.69 ms |
| filters: blur 40 + drop shadows (2000x2000) | 1433.07 ms | **402.15 ms** | 1282.28 ms |
| google-meet logo (blur 1000x1000) | 108.47 ms | **35.04 ms** | 109.08 ms |

| Case (WebAssembly, one process per case) | before | after | @napi-rs/image-wasm32-wasi |
| --- | ---: | ---: | ---: |
| Debian logo (1600x1600) `.png()` | 40.96 ms | 35.25 ms | 60.90 ms |
| Debian logo (1600x1600) raw | 19.33 ms | 14.34 ms | 47.08 ms |
| large canvas: 300 shapes (4000x3000) | 283.10 ms | 197.02 ms | 607.37 ms |
| filters: blur 40 + drop shadows (2000x2000) | 1634.75 ms | **504.72 ms** | 2775.73 ms |
| google-meet logo (blur 1000x1000) | 166.49 ms | **68.30 ms** | 288.41 ms |

- The text pages are left out of the wasm table: neither wasm build has
  fonts (WASI has no system fonts), so both draw only the background.
- `--wasm` runs each case in its own process (as above): in one long
  process upstream's wasm build runs out of its 4 GB memory, because
  Node.js does not know about the memory the wasm side holds for each
  `Transformer` and collects them too late. This package's build used to
  as well; its `Transformer`s and `Buffer`s now report that memory
  (`src/extmem.zig`), and a loop of 4000x3000 renders stays under 600 MB
  of wasm memory.
- What changed: plutovg's rasterizer keeps a band's cells in a dense array
  with a bitmap of the cells in use (reused within a canvas); source-over
  of solid colors and of gradient / image rows works on 8 pixels at a
  time; the filters' box and IIR blurs read memory in order on vectors;
  the color-space conversion and the conversion to straight RGBA use
  tables; a text element's glyph outlines are read from the font once.

### Optimizers (`micro.mjs`, `BENCH_TIME=1500`, median)

Same inputs. `losslessCompressPng` and `pngQuantize` use several threads on
both napi-zig-image and `@napi-rs/image` (oxipng's filter trials, the
quantizer's sharded passes). sharp's rows are its nearest one-thread
equivalents: a zlib level 9 re-encode with adaptive filtering, libimagequant
(`palette: true`), and a lossy mozjpeg re-encode. sharp has no lossless JPEG
transcode.

| Operation | napi-zig-image | @napi-rs/image | sharp | Output size (zig / rs / sharp) |
| --- | ---: | ---: | ---: | --- |
| `losslessCompressPng` | **304.11 ms** | 386.54 ms | 278.64 ms | 893539 / 893539 / 1024318 B |
| `pngQuantize` (defaults) | 637.87 ms | 1183.19 ms | 582.48 ms | 288650 / 288650 / 314832 B |
| `pngQuantize` `maxQuality: 75` | **632.60 ms** | 881.28 ms | 675.86 ms | 262547 / 262547 / 315675 B |
| `compressJpeg` (lossless) | 55.45 ms | 53.10 ms | | 186301 / 186301 B |
| `compressJpeg` `quality: 75` | 41.55 ms | **17.89 ms** | 56.63 ms | 65613 / 102088 / 65603 B |

### Notes

- **AVIF** is libaom on both sides, 3.15 here and 3.11 upstream (with libavif
  1.4 against 1.0). libavif 1.4 would tune libaom for its new "iq" metric,
  which spends about 30% more time per image on one thread (files about 20%
  smaller at the same quality number); this port sets upstream's SSIM tune,
  so times and sizes are close to upstream's. Decoding is libaom here and
  dav1d upstream; the pixels are identical.
- **JPEG XL** is libjxl 0.13 here (SSE2/SSE4/AVX2 picked at run time) and
  jxl-rs 0.8 upstream, which decodes on one thread. libjxl gets a thread
  pool (`src/jxl_runner.zig`, up to 7 workers besides the caller, used by
  one decode at a time; the output does not depend on the thread count), so
  one decode at a time is 2-3x faster than upstream. On one thread (when
  several decodes run at once, or on WebAssembly) the lossy (VarDCT) file
  decodes about 15-40% slower than jxl-rs: libjxl's entropy decoding and
  render pipeline are slower. The pixels are identical for the lossless
  file and within 1 level for the lossy one.
- **TIFF and BMP** here are uncompressed 2.8 MB files: the time is mostly
  memory traffic (allocating, filling and copying the image out to a
  `Buffer`), so it depends on whether fresh pages are faulted in. A
  `Transformer` frees its copy of the input as soon as it is decoded, and
  the allocator keeps a few freed image-sized blocks for the next calls
  (see "Before / after the large-block cache"), so the output `Buffer`
  mostly reuses pages already mapped. The encoded bytes are identical to
  upstream's.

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
  exactly (same pass order, `pmaddwd` pairs of i16 weights, same rounding),
  with output byte-identical to upstream at every SIMD level. An opaque
  RGBA source is read in place instead of being premultiplied into a copy.
- **resize** (image-rs' filter path) is byte-identical to upstream and is
  faster thanks to the vectorised vertical pass.
- **PNG encode** uses libdeflate level 6 (upstream: miniz_oxide level 6
  through flate2), so the bytes differ slightly. `CompressionType.Fast`
  (and the PNG inside an ICO) is a port of fdeflate, as upstream's png
  crate uses, with byte-identical output. Its lazy matcher indexes
  only the last 48 positions of a match of the maximum length (a small
  addition to the vendored libdeflate, enabled by the PNG encoder only):
  long runs (flat or transparent areas) no longer cost one hash insertion
  per byte, which halved the `fromSvg(...).png()` encode, and photos are
  unaffected. The filters (and oxipng's) run at the CPU's SIMD level.
- **losslessCompressPng** is a port of oxipng 10.2.1 on libdeflate, as
  upstream uses. Its output is byte-identical to upstream for every option
  set in the parity tests.
- **pngQuantize** is a port of upstream's own quantizer (OkLab median cut,
  k-means, split/merge refinement, dithered remap) and its output is
  byte-identical. Like upstream, it runs AVX2 or AVX-512 code when the CPU
  has it (the whole quantizer is compiled per level).
- **compressJpeg** without a quality (or with quality 100) is the same
  mozjpeg lossless transcode as upstream, with byte-identical output. With a
  quality below 100, upstream re-encodes with image-rs' baseline encoder;
  this port uses mozjpeg with its default (maximum compression) profile, with
  trellis quantisation. It is slower but its output is about 36% smaller at
  quality 75 and close to sharp's mozjpeg output.

## SVG fidelity (`svg-fidelity.mjs`)

The numbers of the README's Fidelity table: every SVG under a directory is
rendered by `@napi-rs/image` (the reference, cached) and by this package,
one child process per file (30 s limit), and classified by the share of
pixels whose largest premultiplied channel difference is above 32.

```sh
git clone https://github.com/linebender/resvg   # the test suite: crates/resvg/tests/tests
node bench/svg-fidelity.mjs refs    resvg/crates/resvg/tests/tests /tmp/refs
node bench/svg-fidelity.mjs compare resvg/crates/resvg/tests/tests /tmp/refs out.json [--only=text]
```

Both sides find fonts through fontconfig on Linux, so `FONTCONFIG_FILE`
selects the same fonts for both. resvg's own tests use the fonts in
`crates/resvg/tests/fonts` with these generic families; to measure with
them, write a `fonts.conf` like the one below and set
`FONTCONFIG_FILE=/path/to/fonts.conf` for both the `refs` and the
`compare` run (the references must be made with the same fonts):

```xml
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <dir>/path/to/resvg/crates/resvg/tests/fonts</dir>
  <alias><family>serif</family><prefer><family>Noto Serif</family></prefer></alias>
  <alias><family>sans-serif</family><prefer><family>Noto Sans</family></prefer></alias>
  <alias><family>cursive</family><prefer><family>Yellowtail</family></prefer></alias>
  <alias><family>fantasy</family><prefer><family>Sedgwick Ave Display</family></prefer></alias>
  <alias><family>monospace</family><prefer><family>Noto Mono</family></prefer></alias>
</fontconfig>
```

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

Same machine and caveats as above (4 vCPUs, Node 22.23, `BENCH_TIME=1500`,
the average of two runs).
The AVIF input is the PNG fixture encoded by this package (q70, speed 8),
the WebP input the same at q90.

| Operation | napi-zig-image (wasm) | @napi-rs/image-wasm32-wasi | napi-zig-image (native) |
| --- | ---: | ---: | ---: |
| decode PNG | 9.03 ms | 9.20 ms | 6.01 ms |
| decode JPEG | 8.09 ms | 8.33 ms | 4.72 ms |
| decode WebP | **16.32 ms** | 22.53 ms | 10.97 ms |
| decode AVIF | **57.03 ms** | 89.23 ms | 32.79 ms |
| resize Lanczos3 to 256 | **8.21 ms** | 9.76 ms | 3.41 ms |
| encode PNG | **36.20 ms** | 44.24 ms | 27.46 ms |
| encode JPEG q90 | **13.84 ms** | 22.88 ms | 5.78 ms |
| encode WebP q90 | 149.84 ms | 147.16 ms | 60.19 ms |
| encode AVIF q70 speed 8 | 577.12 ms | 599.65 ms | 112.91 ms |
| `fromSvg` (Debian logo, 1600x1600) to PNG | **28.23 ms** | 46.35 ms | 21.20 ms |
| `losslessCompressPng` | **553.04 ms** | 671.66 ms | 277.24 ms |
| `pngQuantize` | **1586.48 ms** | 2345.81 ms | 589.95 ms |
| throughput: JPEG → resize(256) → WebP q75, 4 in flight | **157.4 ops/s** | 108.0 ops/s | 394.3 ops/s |

Before / after this round (commit 7542ba1 against this one, the same
script, two runs each, averaged; the upstream column is from the "after"
runs):

| Operation | before | after | @napi-rs/image-wasm32-wasi |
| --- | ---: | ---: | ---: |
| decode PNG | 9.54 ms | 9.03 ms | 9.20 ms |
| decode JPEG | 9.43 ms | **8.09 ms** | 8.33 ms |
| resize Lanczos3 to 256 | 18.37 ms | **8.21 ms** | 9.76 ms |
| encode PNG | 37.45 ms | 36.20 ms | 44.24 ms |
| `fromSvg` (Debian logo) to PNG | 30.21 ms | 28.23 ms | 46.35 ms |
| `pngQuantize` | 2523.57 ms | **1586.48 ms** | 2345.81 ms |
| throughput, 4 in flight | 112.9 ops/s | **157.4 ops/s** | 108.0 ops/s |

The earlier table here had PNG and JPEG decoding at 14 ms against 8.5-10
ms upstream; measured again now, with the current script, 7542ba1 decodes
both in about 9.5 ms, so most of that gap was the measurement. This round
adds the SIMD128 Adler-32 and JPEG IDCT / color
conversion, and takes the 128-bit multiplies and libm calls out of the
quantizer. `blur(3)` went from 23.5 to 13.5 ms and `huerotate(90)` from
14.6 to 8.4 ms (`sweep.mjs`, `BENCH_WASM=1`). The module grew from
8,611,836 to 8,744,512 bytes (2,512,332 to 2,540,168 gzipped).

- The wasm build has SIMD128 on (libwebp, Highway / libjxl, the Zig
  `@Vector` kernels such as `resize`); upstream's is built without it.
  libaom has no wasm SIMD and runs its C code; mozjpeg's IDCT and color
  conversion and libdeflate's Adler-32 have SIMD128 versions here.
- **JPEG decode** is mozjpeg with SIMD128 versions of its accurate IDCT
  and YCbCr → RGB conversion (`src/c/jsimd_wasm.c`, the same integer
  arithmetic as the C code, so the same pixels; mozjpeg's own SIMD is
  x86 / Arm only); upstream is zune-jpeg. **PNG decode** is libdeflate
  with a SIMD128 Adler-32 (`src/adler32.zig`); most of the remaining time
  is libdeflate's inflate.
- These numbers are from the codec round only; the SVG round (see
  `svg.mjs` above) was measured separately and brings `fromSvg` to about
  29 ms on its own.
- `losslessCompressPng` (and `pngQuantize`) use one thread per call on
  wasm (a wasm thread is a JS worker; the pool's threads run the calls);
  natively they use every core.
- Binary size: 8.8 MB (2.6 MB gzipped) here against 12.2 MB (4.2 MB
  gzipped) upstream.
