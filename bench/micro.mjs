// Per-operation latency, one operation at a time (no concurrency), against
// @napi-rs/image and sharp. Inputs are the test fixtures: a 1024x681 RGBA
// PNG and a 1024x678 RGB JPEG. "resize" and "encode" start from raw pixels
// (`fromRgbaPixels` / sharp's raw input) so the decode is not timed again.
//
//   node bench/micro.mjs     (BENCH_TIME=ms per measurement, default 2000,
//                             BENCH_FILTER=regex to run some cases only)
//
// sharp runs with sharp.concurrency(1) (one libvips thread per
// operation) so that every library uses one core per operation, except
// for the optimizers (see the comment above their cases).
import { readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

import sharp from 'sharp'
import * as napirs from '@napi-rs/image'
import * as zig from '../index.mjs'

const ROOT = join(fileURLToPath(import.meta.url), '..', '..')
const PNG = readFileSync(join(ROOT, 'test/fixtures/un-optimized.png'))
const JPEG = readFileSync(join(ROOT, 'test/fixtures/un-optimized.jpg'))
const TIME = Number(process.env.BENCH_TIME ?? 2000)

sharp.concurrency(1)
sharp.cache(false)

const RGBA = new zig.Transformer(PNG).rawPixelsSync()
const W = 1024
const H = 681
const raw = { raw: { width: W, height: H, channels: 4 } }
// The same image as AVIF (upstream's encoder, default options), TIFF and BMP.
const SMALL = Buffer.from(napirs.Transformer.fromRgbaPixels(RGBA, W, H).resize(256).rawPixelsSync())
const SMALL_H = SMALL.length / 1024
const AVIF = new napirs.Transformer(PNG).avifSync()
const TIFF = new napirs.Transformer(PNG).tiffSync()
const BMP = new napirs.Transformer(PNG).bmpSync()
// SVG: the Debian logo upstream tests with. fromSvg() renders it at the
// smallest power-of-two scale that makes it at least 1000 px wide or
// tall; sharp (librsvg) gets the density that gives the same size.
const SVG = readFileSync(join(ROOT, 'test/fixtures/input-debian.svg'))
const svgWidth = (await sharp(SVG).metadata()).width
const SVG_DENSITY = (72 * napirs.Transformer.fromSvg(SVG).metadataSync().width) / svgWidth

// The same image as JPEG XL (bench/*.jxl, made with libjxl 0.7's encoder,
// effort 7): VarDCT at distance 1 and lossless (modular).
const JXL_D1 = readFileSync(join(ROOT, 'bench/un-optimized-d1.jxl'))
const JXL_LOSSLESS = readFileSync(join(ROOT, 'bench/un-optimized-lossless.jxl'))

const cases = {
  'decode PNG': {
    'napi-zig-image': () => new zig.Transformer(PNG).rawPixels(),
    '@napi-rs/image': () => new napirs.Transformer(PNG).rawPixels(),
    sharp: () => sharp(PNG).raw().toBuffer(),
  },
  'decode JPEG': {
    'napi-zig-image': () => new zig.Transformer(JPEG).rawPixels(),
    '@napi-rs/image': () => new napirs.Transformer(JPEG).rawPixels(),
    sharp: () => sharp(JPEG).raw().toBuffer(),
  },
  'resize Lanczos3 to 256 (resize)': {
    'napi-zig-image': () => zig.Transformer.fromRgbaPixels(RGBA, W, H).resize(256).rawPixels(),
    '@napi-rs/image': () => napirs.Transformer.fromRgbaPixels(RGBA, W, H).resize(256).rawPixels(),
    sharp: () => sharp(RGBA, raw).resize(256).raw().toBuffer(),
  },
  'resize Lanczos3 to 256 (fastResize)': {
    'napi-zig-image': () => zig.Transformer.fromRgbaPixels(RGBA, W, H).fastResize({ width: 256 }).rawPixels(),
    '@napi-rs/image': () => napirs.Transformer.fromRgbaPixels(RGBA, W, H).fastResize({ width: 256 }).rawPixels(),
    sharp: () => sharp(RGBA, raw).resize(256).raw().toBuffer(),
  },
  'encode PNG': {
    'napi-zig-image': () => zig.Transformer.fromRgbaPixels(RGBA, W, H).png(),
    '@napi-rs/image': () => napirs.Transformer.fromRgbaPixels(RGBA, W, H).png(),
    sharp: () => sharp(RGBA, raw).png().toBuffer(),
  },
  'encode JPEG q90': {
    'napi-zig-image': () => zig.Transformer.fromRgbaPixels(RGBA, W, H).jpeg(90),
    '@napi-rs/image': () => napirs.Transformer.fromRgbaPixels(RGBA, W, H).jpeg(90),
    sharp: () => sharp(RGBA, raw).jpeg({ quality: 90 }).toBuffer(),
  },
  'encode WebP q90': {
    'napi-zig-image': () => zig.Transformer.fromRgbaPixels(RGBA, W, H).webp(90),
    '@napi-rs/image': () => napirs.Transformer.fromRgbaPixels(RGBA, W, H).webp(90),
    sharp: () => sharp(RGBA, raw).webp({ quality: 90 }).toBuffer(),
  },
  'encode WebP lossless': {
    'napi-zig-image': () => zig.Transformer.fromRgbaPixels(RGBA, W, H).webpLossless(),
    '@napi-rs/image': () => napirs.Transformer.fromRgbaPixels(RGBA, W, H).webpLossless(),
    sharp: () => sharp(RGBA, raw).webp({ lossless: true }).toBuffer(),
  },
  // The standalone optimizers. losslessCompressPng and pngQuantize use
  // several threads on both sides (oxipng's filter trials, the quantizer's
  // k-means); sharp's rows are its nearest equivalents on one thread: a
  // zlib level 9 re-encode with adaptive filtering, libimagequant, and a
  // lossy mozjpeg re-encode (sharp has no lossless JPEG transcode).
  'losslessCompressPng': {
    'napi-zig-image': () => zig.losslessCompressPng(PNG),
    '@napi-rs/image': () => napirs.losslessCompressPng(PNG),
    sharp: () => sharp(PNG).png({ compressionLevel: 9, adaptiveFiltering: true }).toBuffer(),
  },
  'pngQuantize (defaults)': {
    'napi-zig-image': () => zig.pngQuantize(PNG),
    '@napi-rs/image': () => napirs.pngQuantize(PNG),
    sharp: () => sharp(PNG).png({ palette: true }).toBuffer(),
  },
  'pngQuantize maxQuality 75': {
    'napi-zig-image': () => zig.pngQuantize(PNG, { maxQuality: 75 }),
    '@napi-rs/image': () => napirs.pngQuantize(PNG, { maxQuality: 75 }),
    sharp: () => sharp(PNG).png({ palette: true, quality: 75 }).toBuffer(),
  },
  'compressJpeg (lossless)': {
    'napi-zig-image': () => zig.compressJpeg(JPEG),
    '@napi-rs/image': () => napirs.compressJpeg(JPEG),
  },
  'compressJpeg quality 75': {
    'napi-zig-image': () => zig.compressJpeg(JPEG, { quality: 75 }),
    '@napi-rs/image': () => napirs.compressJpeg(JPEG, { quality: 75 }),
    sharp: () => sharp(JPEG).jpeg({ quality: 75, mozjpeg: true }).toBuffer(),
  },
  'encode AVIF (default options)': {
    'napi-zig-image': () => zig.Transformer.fromRgbaPixels(RGBA, W, H).avif(),
    '@napi-rs/image': () => napirs.Transformer.fromRgbaPixels(RGBA, W, H).avif(),
    // (sharp's defaults differ: quality 50, 4:2:0, effort 4; these are upstream's.)
    sharp: () => sharp(RGBA, raw).avif({ quality: 80, chromaSubsampling: '4:4:4', effort: 4 }).toBuffer(),
  },
  'decode AVIF': {
    'napi-zig-image': () => new zig.Transformer(AVIF).rawPixels(),
    '@napi-rs/image': () => new napirs.Transformer(AVIF).rawPixels(),
    sharp: () => sharp(AVIF).raw().toBuffer(),
  },
  'encode TIFF': {
    'napi-zig-image': () => zig.Transformer.fromRgbaPixels(RGBA, W, H).tiff(),
    '@napi-rs/image': () => napirs.Transformer.fromRgbaPixels(RGBA, W, H).tiff(),
    sharp: () => sharp(RGBA, raw).tiff().toBuffer(),
  },
  'decode TIFF': {
    'napi-zig-image': () => new zig.Transformer(TIFF).rawPixels(),
    '@napi-rs/image': () => new napirs.Transformer(TIFF).rawPixels(),
    // (image-rs writes RGBA TIFFs without ExtraSamples, which libtiff warns about.)
    sharp: () => sharp(TIFF, { failOn: 'none' }).raw().toBuffer(),
  },
  // (sharp has no BMP support.)
  'encode BMP': {
    'napi-zig-image': () => zig.Transformer.fromRgbaPixels(RGBA, W, H).bmp(),
    '@napi-rs/image': () => napirs.Transformer.fromRgbaPixels(RGBA, W, H).bmp(),
  },
  'decode BMP': {
    'napi-zig-image': () => new zig.Transformer(BMP).rawPixels(),
    '@napi-rs/image': () => new napirs.Transformer(BMP).rawPixels(),
  },
  // (A 256x170 image: the PNG inside, fast compression. sharp has no ICO.)
  'encode ICO': {
    'napi-zig-image': () => zig.Transformer.fromRgbaPixels(SMALL, 256, SMALL_H).ico(),
    '@napi-rs/image': () => napirs.Transformer.fromRgbaPixels(SMALL, 256, SMALL_H).ico(),
  },
  'fromSvg (Debian logo) .rawPixels()': {
    'napi-zig-image': () => zig.Transformer.fromSvg(SVG).rawPixels(),
    '@napi-rs/image': () => napirs.Transformer.fromSvg(SVG).rawPixels(),
    sharp: () => sharp(SVG, { density: SVG_DENSITY }).ensureAlpha().raw().toBuffer(),
  },
  'fromSvg (Debian logo) .png()': {
    'napi-zig-image': () => zig.Transformer.fromSvg(SVG).png(),
    '@napi-rs/image': () => napirs.Transformer.fromSvg(SVG).png(),
    sharp: () => sharp(SVG, { density: SVG_DENSITY }).png().toBuffer(),
  },
  // (sharp's prebuilt libvips has no JPEG XL support.)
  'decode JXL (lossy, d1)': {
    'napi-zig-image': () => new zig.Transformer(JXL_D1).rawPixels(),
    '@napi-rs/image': () => new napirs.Transformer(JXL_D1).rawPixels(),
  },
  'decode JXL (lossless)': {
    'napi-zig-image': () => new zig.Transformer(JXL_LOSSLESS).rawPixels(),
    '@napi-rs/image': () => new napirs.Transformer(JXL_LOSSLESS).rawPixels(),
  },
}

async function measure(fn) {
  for (let i = 0; i < 3; i++) await fn()
  const times = []
  const end = performance.now() + TIME
  let size = 0
  while (performance.now() < end || times.length < 10) {
    const t0 = performance.now()
    const out = await fn()
    times.push(performance.now() - t0)
    size = out.length
  }
  times.sort((a, b) => a - b)
  return { median: times[times.length >> 1], runs: times.length, size }
}

const results = []
// BENCH_FILTER=regex runs only the matching cases (case-insensitive).
const only = process.env.BENCH_FILTER && new RegExp(process.env.BENCH_FILTER, 'i')
for (const [name, libs] of Object.entries(cases)) {
  if (only && !only.test(name)) continue
  const row = { case: name }
  for (const [lib, fn] of Object.entries(libs)) {
    const r = await measure(fn)
    row[lib] = r
    console.log(`${name.padEnd(38)} ${lib.padEnd(15)} ${r.median.toFixed(2).padStart(8)} ms  (${r.runs} runs, ${r.size} bytes)`)
  }
  results.push(row)
}
if (process.env.BENCH_JSON) writeFileSync(process.env.BENCH_JSON, JSON.stringify(results, null, 2))
