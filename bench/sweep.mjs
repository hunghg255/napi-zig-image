// A broad latency sweep against @napi-rs/image: every decode and encode
// format, every resize filter, the pixel operations and the optimizers,
// one operation at a time. The two libraries alternate in short rounds so
// that drift on a shared machine hits both alike.
//
//   node bench/sweep.mjs   (BENCH_TIME=ms per case and library, default 1500,
//                           BENCH_FILTER=regex, BENCH_JSON=out.json)
//
// BENCH_WASM=1 compares the WebAssembly builds instead: this package's
// wasm32-wasi-threads build (npm run build:wasm) against
// @napi-rs/image-wasm32-wasi (run with `node --no-warnings --expose-gc`).
import { readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

import { createRequire } from 'node:module'

const require = createRequire(import.meta.url)
const WASM = !!process.env.BENCH_WASM
const napirs = WASM ? require('@napi-rs/image-wasm32-wasi') : require('@napi-rs/image')
const zig = WASM ? require('../napi-zig-image.wasm32-wasi-threads.cjs') : await import('../index.mjs')

const ROOT = join(fileURLToPath(import.meta.url), '..', '..')
const PNG = readFileSync(join(ROOT, 'test/fixtures/un-optimized.png'))
const JPEG = readFileSync(join(ROOT, 'test/fixtures/un-optimized.jpg'))
const JXL_D1 = readFileSync(join(ROOT, 'bench/un-optimized-d1.jxl'))
const JXL_LOSSLESS = readFileSync(join(ROOT, 'bench/un-optimized-lossless.jxl'))
const TIME = Number(process.env.BENCH_TIME ?? 1500)

// Every input is a plain Buffer of its own. (A wasm build's outputs are
// views into its memory, and emnapi copies the whole ArrayBuffer behind a
// view it is given, so passing one build's output to the other would time
// a copy of the other's entire memory.)
const own = (b) => Buffer.from(b)
const RGBA = own(new zig.Transformer(PNG).rawPixelsSync())
const W = 1024
const H = 681
const SMALL = own(napirs.Transformer.fromRgbaPixels(RGBA, W, H).resize(256).rawPixelsSync())
const SH = SMALL.length / 4 / 256
// Encoded inputs, all made by upstream (default options).
const up = () => napirs.Transformer.fromRgbaPixels(RGBA, W, H)
const inputs = {
  PNG,
  JPEG,
  WebP: up().webpSync(90),
  'WebP lossless': up().webpLosslessSync(),
  AVIF: up().avifSync(),
  TIFF: up().tiffSync(),
  BMP: up().bmpSync(),
  ICO: napirs.Transformer.fromRgbaPixels(SMALL, 256, SH).icoSync(),
  PNM: up().pnmSync(),
  TGA: up().tgaSync(),
  'JXL lossy': JXL_D1,
  'JXL lossless': JXL_LOSSLESS,
}
const both = (f) => ({ zig: () => f(zig), rs: () => f(napirs) })
const cases = {}
for (const [name, buf] of Object.entries(inputs)) inputs[name] = own(buf)
for (const [name, buf] of Object.entries(inputs)) cases[`decode ${name}`] = both((m) => new m.Transformer(buf).rawPixels())
const fromRaw = (m) => m.Transformer.fromRgbaPixels(RGBA, W, H)
cases['raw → rawPixels (baseline)'] = both((m) => fromRaw(m).rawPixels())
cases['encode PNG'] = both((m) => fromRaw(m).png())
cases['encode JPEG q90'] = both((m) => fromRaw(m).jpeg(90))
cases['encode WebP q90'] = both((m) => fromRaw(m).webp(90))
cases['encode WebP lossless'] = both((m) => fromRaw(m).webpLossless())
cases['encode AVIF speed 8'] = both((m) => fromRaw(m).avif({ speed: 8 }))
cases['encode TIFF'] = both((m) => fromRaw(m).tiff())
cases['encode BMP'] = both((m) => fromRaw(m).bmp())
cases['encode ICO (256 px)'] = both((m) => m.Transformer.fromRgbaPixels(SMALL, 256, SH).ico())
cases['encode PNM'] = both((m) => fromRaw(m).pnm())
cases['encode TGA'] = both((m) => fromRaw(m).tga())
for (const [f, name] of ['Nearest', 'Triangle', 'CatmullRom', 'Gaussian', 'Lanczos3'].entries())
  cases[`resize ${name} → 256`] = both((m) => fromRaw(m).resize(256, null, f).rawPixels())
cases['resize Lanczos3 → 2048 (up)'] = both((m) => fromRaw(m).resize(2048, null, 4).rawPixels())
for (const [f, name] of ['Box', 'Bilinear', 'Hamming', 'CatmullRom', 'Mitchell', 'Lanczos3'].entries())
  cases[`fastResize ${name} → 256`] = both((m) => fromRaw(m).fastResize({ width: 256, filter: f }).rawPixels())
cases['fastResize Nearest → 256'] = both((m) => fromRaw(m).fastResize({ width: 256, resizeAlg: 0 }).rawPixels())
cases['grayscale'] = both((m) => fromRaw(m).grayscale().rawPixels())
cases['invert'] = both((m) => fromRaw(m).invert().rawPixels())
cases['blur(3)'] = both((m) => fromRaw(m).blur(3).rawPixels())
cases['unsharpen(2, 5)'] = both((m) => fromRaw(m).unsharpen(2, 5).rawPixels())
cases['adjustContrast(20)'] = both((m) => fromRaw(m).adjustContrast(20).rawPixels())
cases['brighten(20)'] = both((m) => fromRaw(m).brighten(20).rawPixels())
cases['huerotate(90)'] = both((m) => fromRaw(m).huerotate(90).rawPixels())
cases['opacity(0.5)'] = both((m) => fromRaw(m).opacity(0.5).rawPixels())
cases['crop'] = both((m) => fromRaw(m).crop(100, 100, 600, 400).rawPixels())
for (const o of [2, 3, 4, 5, 6, 7, 8]) cases[`rotate(${o})`] = both((m) => fromRaw(m).rotate(o).rawPixels())
const OVER = own(napirs.Transformer.fromRgbaPixels(SMALL, 256, SH).pngSync())
cases['overlay 256 px PNG'] = both((m) => fromRaw(m).overlay(OVER, 100, 100).rawPixels())
cases['JPEG → EXIF rotate → resize 225 → JPEG'] = both((m) => new m.Transformer(JPEG).rotate().resize(225).jpeg(75))
cases['losslessCompressPng'] = both((m) => m.losslessCompressPng(PNG))
cases['pngQuantize'] = both((m) => m.pngQuantize(PNG))
cases['compressJpeg (lossless)'] = both((m) => m.compressJpeg(JPEG))
cases['compressJpeg q75'] = both((m) => m.compressJpeg(JPEG, { quality: 75 }))
cases['metadata PNG'] = both((m) => new m.Transformer(PNG).metadata())

async function measure(fns) {
  const times = fns.map(() => [])
  const sizes = fns.map(() => 0)
  for (const f of fns) for (let i = 0; i < 2; i++) await f()
  const slice = Math.max(50, TIME / 10)
  for (let round = 0; round < 10; round++) {
    for (let k = 0; k < fns.length; k++) {
      const end = performance.now() + slice
      let n = 0
      while (performance.now() < end || n < 1) {
        const t0 = performance.now()
        const out = await fns[k]()
        times[k].push(performance.now() - t0)
        sizes[k] = out.length ?? 0
        n++
      }
      // (With --expose-gc: collect the outputs now. A wasm build frees an
      // output's memory only when its Buffer is collected, and upstream's
      // runs out of memory without this.)
      globalThis.gc?.()
    }
  }
  return times.map((t, k) => {
    t.sort((a, b) => a - b)
    return { median: t[t.length >> 1], runs: t.length, size: sizes[k] }
  })
}

const only = process.env.BENCH_FILTER && new RegExp(process.env.BENCH_FILTER, 'i')
const results = []
for (const [name, { zig: z, rs }] of Object.entries(cases)) {
  if (only && !only.test(name)) continue
  let r
  try {
    r = await measure([z, rs])
  } catch (e) {
    console.log(`${name.padEnd(42)} error: ${e.message}`)
    continue
  }
  const ratio = r[0].median / r[1].median
  const flag = ratio > 1.05 ? '  <-- slower' : ''
  console.log(
    `${name.padEnd(42)} ${r[0].median.toFixed(2).padStart(9)} ms ${r[1].median.toFixed(2).padStart(9)} ms  x${ratio.toFixed(2)}  ${r[0].size}/${r[1].size} B${flag}`,
  )
  results.push({ case: name, zig: r[0], rs: r[1], ratio })
}
if (process.env.BENCH_JSON) writeFileSync(process.env.BENCH_JSON, JSON.stringify(results, null, 2))
