// The WebAssembly builds in Node.js: napi-zig-image's wasm32-wasi-threads
// build (npm run build:wasm) against upstream's @napi-rs/image-wasm32-wasi
// (a dev dependency), with this package's native binary for reference.
//
//   node --no-warnings bench/wasm.mjs   (BENCH_TIME=ms per measurement, default 2000,
//                                        BENCH_FILTER=regex)
//
// Per operation: the median latency of one call at a time (the async
// methods, which run on a wasm thread of each build's pool). The last
// case is throughput: 4 pipelines in flight (decode, resize, encode WebP).
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

const require = createRequire(import.meta.url)
const ROOT = join(fileURLToPath(import.meta.url), '..', '..')
const TIME = Number(process.env.BENCH_TIME ?? 2000)
const FILTER = process.env.BENCH_FILTER ? new RegExp(process.env.BENCH_FILTER) : null

const libs = {
  'napi-zig-image (wasm)': require(join(ROOT, 'napi-zig-image.wasm32-wasi-threads.cjs')),
  '@napi-rs/image-wasm32-wasi': require('@napi-rs/image-wasm32-wasi'),
}
try {
  process.env.NAPI_ZIG_IMAGE_FORCE_WASI = ''
  const native = require(join(ROOT, 'index.js'))
  if (native.__napiBindingTarget === 'native') libs['napi-zig-image (native)'] = native
} catch {}

const PNG = readFileSync(join(ROOT, 'test/fixtures/un-optimized.png'))
const JPEG = readFileSync(join(ROOT, 'test/fixtures/un-optimized.jpg'))
const SVG = readFileSync(join(ROOT, 'test/fixtures/input-debian.svg'))
const ref = libs['napi-zig-image (wasm)']
// Inputs are plain Buffers of their own: a wasm build's outputs are views
// into its memory, and emnapi copies the whole ArrayBuffer behind a view it
// is given, so handing one build's output to the other would time a copy of
// the first build's entire memory (tens to hundreds of MB) on every call.
const own = (b) => Buffer.from(b)
const RGBA = own(new ref.Transformer(PNG).rawPixelsSync())
const [W, H] = [1024, 681]
const WEBP = own(new ref.Transformer(PNG).webpSync(90))
const AVIF = own(new ref.Transformer(PNG).avifSync({ quality: 70, speed: 8 }))

const cases = {
  'decode PNG': (m) => new m.Transformer(PNG).rawPixels(),
  'decode JPEG': (m) => new m.Transformer(JPEG).rawPixels(),
  'decode WebP': (m) => new m.Transformer(WEBP).rawPixels(),
  'decode AVIF': (m) => new m.Transformer(AVIF).rawPixels(),
  'resize Lanczos3 to 256': (m) => m.Transformer.fromRgbaPixels(RGBA, W, H).resize(256).rawPixels(),
  'encode PNG': (m) => m.Transformer.fromRgbaPixels(RGBA, W, H).png(),
  'encode JPEG q90': (m) => m.Transformer.fromRgbaPixels(RGBA, W, H).jpeg(90),
  'encode WebP q90': (m) => m.Transformer.fromRgbaPixels(RGBA, W, H).webp(90),
  'encode AVIF q70 speed 8': (m) => m.Transformer.fromRgbaPixels(RGBA, W, H).avif({ quality: 70, speed: 8 }),
  'fromSvg (Debian logo) to PNG': (m) => m.Transformer.fromSvg(SVG).png(),
  'losslessCompressPng': (m) => m.losslessCompressPng(PNG),
  'pngQuantize': (m) => m.pngQuantize(PNG),
}

async function median(fn) {
  await fn()
  await fn()
  const times = []
  const end = performance.now() + TIME
  while (performance.now() < end || times.length < 5) {
    const t = performance.now()
    await fn()
    times.push(performance.now() - t)
  }
  times.sort((a, b) => a - b)
  return times[times.length >> 1]
}

async function throughput(m) {
  const one = () => new m.Transformer(JPEG).resize(256).webp(75)
  await one()
  let done = 0
  const end = performance.now() + TIME
  const start = performance.now()
  await Promise.all(Array.from({ length: 4 }, async () => {
    while (performance.now() < end) {
      await one()
      done++
    }
  }))
  return (done * 1000) / (performance.now() - start)
}

const names = Object.keys(libs)
console.log(`| Operation | ${names.join(' | ')} |`)
console.log(`| --- |${names.map(() => ' ---: |').join('')}`)
for (const [name, op] of Object.entries(cases)) {
  if (FILTER && !FILTER.test(name)) continue
  const cells = []
  for (const lib of names) {
    try {
      cells.push(`${(await median(() => op(libs[lib]))).toFixed(2)} ms`)
    } catch (e) {
      cells.push(`fails (${String(e.message).slice(0, 40)})`)
    }
  }
  console.log(`| ${name} | ${cells.join(' | ')} |`)
}
if (!FILTER || FILTER.test('throughput')) {
  const cells = []
  for (const lib of names) cells.push(`${(await throughput(libs[lib])).toFixed(1)} ops/s`)
  console.log(`| throughput: JPEG -> resize(256) -> WebP q75, 4 in flight | ${cells.join(' | ')} |`)
}
process.exit(0)
