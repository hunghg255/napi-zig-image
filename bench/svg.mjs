// SVG rendering latency against @napi-rs/image (resvg), natively or in
// WebAssembly. Each case is the median time of one synchronous
// `Transformer.fromSvg(svg).rawPixelsSync()` (or `.pngSync()`), one at a
// time (with --wasm, the async `rawPixels()` / `png()`); a corpus case is
// the median time of one pass over every file of a directory (the files
// upstream fails on are skipped).
//
//   node bench/svg.mjs            native: ./index.js against @napi-rs/image
//   node bench/svg.mjs --wasm     the wasm32-wasi-threads build (npm run build:wasm)
//                                 against @napi-rs/image-wasm32-wasi
//
//   BENCH_TIME=ms per measurement (default 2000), BENCH_FILTER=regex,
//   BENCH_JSON=out.json, BENCH_ADDON=<a .node file, or with --wasm a
//   napi-zig-image.wasm32-wasi-threads.cjs, to measure instead of this package's>, and the corpora (any of them may be left out):
//   SVG_LOGOS=<dir>   a directory of logos and icons (bench/README.md)
//   RESVG_TESTS=<dir> resvg's crates/resvg/tests/tests (its filters/,
//                     masking/, structure/ ... directories are used)
import { readFileSync, readdirSync, statSync, writeFileSync, existsSync } from 'node:fs'
import { createRequire } from 'node:module'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

const require = createRequire(import.meta.url)
const ROOT = join(fileURLToPath(import.meta.url), '..', '..')
const TIME = Number(process.env.BENCH_TIME ?? 2000)
const FILTER = process.env.BENCH_FILTER ? new RegExp(process.env.BENCH_FILTER, 'i') : null
const WASM = process.argv.includes('--wasm')

const libs = WASM
  ? {
      'napi-zig-image (wasm)': require(process.env.BENCH_ADDON || join(ROOT, 'napi-zig-image.wasm32-wasi-threads.cjs')),
      '@napi-rs/image-wasm32-wasi': require('@napi-rs/image-wasm32-wasi'),
    }
  : { 'napi-zig-image': require(process.env.BENCH_ADDON || join(ROOT, 'index.js')), '@napi-rs/image': require('@napi-rs/image') }

const NS = 'xmlns="http://www.w3.org/2000/svg"'
const LOREM =
  'Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua.'

// 15 lines of 14 px text on an 800x600 page (rendered at 1600x1200).
const textPage = `<svg ${NS} width="800" height="600"><rect width="800" height="600" fill="white"/>
<g font-family="sans-serif" font-size="14" fill="#222">${Array.from({ length: 15 }, (_, i) => `<text x="20" y="${40 + i * 36}">${LOREM.slice(0, 80 + (i % 4) * 10)}</text>`).join('\n')}</g></svg>`

// A text-heavy page with mixed styles, sizes and a stroke.
const textMixed = `<svg ${NS} width="800" height="600"><rect width="800" height="600" fill="#fafafa"/>
<text x="20" y="50" font-family="serif" font-size="36" font-weight="bold" fill="#123">A heading in serif</text>
${Array.from({ length: 20 }, (_, i) => `<text x="20" y="${90 + i * 24}" font-family="${i % 2 ? 'serif' : 'sans-serif'}" font-size="${11 + (i % 5)}">${LOREM.slice(0, 70)} <tspan font-style="italic" fill="#a00">emphasis</tspan> <tspan font-weight="bold">bold</tspan></text>`).join('\n')}
<text x="400" y="580" text-anchor="middle" font-family="sans-serif" font-size="48" fill="none" stroke="#06c" stroke-width="1.5">Outlined</text></svg>`

// A 4000x3000 canvas of overlapping shapes, gradients, strokes and group opacity.
const largeCanvas = (() => {
  let s = `<svg ${NS} width="4000" height="3000"><defs>
<linearGradient id="l" x2="1" y2="1"><stop offset="0" stop-color="#f80"/><stop offset="1" stop-color="#08f" stop-opacity="0.5"/></linearGradient>
<radialGradient id="r"><stop offset="0" stop-color="#fff"/><stop offset="1" stop-color="#0a4"/></radialGradient></defs>
<rect width="4000" height="3000" fill="url(#l)"/>`
  let seed = 7
  const rnd = () => ((seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff)
  for (let i = 0; i < 300; i++) {
    const x = rnd() * 4000, y = rnd() * 3000, r = 20 + rnd() * 200
    if (i % 3 === 0) s += `<circle cx="${x.toFixed(1)}" cy="${y.toFixed(1)}" r="${r.toFixed(1)}" fill="url(#r)" opacity="0.7"/>`
    else if (i % 3 === 1) s += `<rect x="${x.toFixed(1)}" y="${y.toFixed(1)}" width="${(r * 1.5).toFixed(1)}" height="${r.toFixed(1)}" rx="12" fill="hsl(${i * 37 % 360},70%,50%)" stroke="#000" stroke-width="4" fill-opacity="0.6"/>`
    else s += `<path d="M${x.toFixed(1)} ${y.toFixed(1)} c ${r} ${-r} ${2 * r} ${r} ${3 * r} 0 s ${r} ${-r} ${2 * r} ${r}" fill="none" stroke="hsl(${i * 53 % 360},80%,40%)" stroke-width="${(2 + rnd() * 10).toFixed(1)}" stroke-dasharray="20 8"/>`
  }
  return s + '</svg>'
})()

// A large Gaussian blur and drop shadows on a 2000x2000 canvas.
const filterCanvas = `<svg ${NS} width="2000" height="2000"><defs>
<filter id="b" x="-20%" y="-20%" width="140%" height="140%"><feGaussianBlur stdDeviation="40"/></filter>
<filter id="s"><feDropShadow dx="12" dy="12" stdDeviation="8" flood-opacity="0.5"/></filter></defs>
<g filter="url(#b)"><circle cx="700" cy="700" r="500" fill="#e33"/><rect x="900" y="900" width="900" height="900" fill="#36e"/></g>
<g filter="url(#s)">${Array.from({ length: 16 }, (_, i) => `<rect x="${100 + (i % 4) * 450}" y="${100 + (i >> 2) * 450}" width="300" height="300" rx="30" fill="hsl(${i * 22},70%,55%)"/>`).join('')}</g></svg>`

const cases = {}
const svgCase = (name, svg, png) => (cases[name] = { files: [Buffer.from(svg)], png })
svgCase('Debian logo (1600x1600) .png()', readFileSync(join(ROOT, 'test/fixtures/input-debian.svg')), true)
svgCase('Debian logo (1600x1600) raw', readFileSync(join(ROOT, 'test/fixtures/input-debian.svg')))
svgCase('text page: 15 lines of 14 px (1600x1200)', textPage)
svgCase('text page: mixed styles (1600x1200)', textMixed)
svgCase('large canvas: 300 shapes (4000x3000)', largeCanvas)
svgCase('filters: blur 40 + drop shadows (2000x2000)', filterCanvas)

// BENCH_DUMP=<dir> writes the generated SVGs there (for profiling).
if (process.env.BENCH_DUMP) {
  for (const [name, c] of Object.entries(cases)) writeFileSync(join(process.env.BENCH_DUMP, name.replace(/[^a-z0-9]+/gi, '-') + '.svg'), c.files[0])
}

// The files upstream crashes on, hangs on (minutes) or rejects.
const SKIP = /recursive|feMorphology|huge-region|path-with-marker|negative-size|zero-size|not-UTF-8/
function collect(dir) {
  const out = []
  const walk = (d) => {
    for (const n of readdirSync(d).sort()) {
      const p = join(d, n)
      if (statSync(p).isDirectory()) walk(p)
      else if (n.endsWith('.svg') && !SKIP.test(p)) out.push(p)
    }
  }
  walk(dir)
  return out
}
if (process.env.SVG_LOGOS && existsSync(process.env.SVG_LOGOS)) {
  const dir = process.env.SVG_LOGOS
  const meet = collect(dir).find((f) => f.endsWith('/google-meet.svg'))
  if (meet) cases['google-meet logo (blur 1000x1000)'] = { files: [readFileSync(meet)] }
  cases[`logos and icons corpus (one pass)`] = { files: collect(dir).map((f) => readFileSync(f)) }
}
if (process.env.RESVG_TESTS && existsSync(process.env.RESVG_TESTS)) {
  for (const sub of ['filters', 'masking', 'painting', 'paint-servers', 'shapes', 'structure', 'text']) {
    const d = join(process.env.RESVG_TESTS, sub)
    if (existsSync(d)) cases[`resvg tests: ${sub}/ (one pass)`] = { files: collect(d).map((f) => readFileSync(f)) }
  }
}

// One pass: the summed time of each render. Node.js runs the finalizers of
// native objects only when the event loop turns, so it is let turn after
// each file (a synchronous loop over a corpus would hold gigabytes).
async function pass(m, c) {
  let total = 0
  for (const f of c.files) {
    const t = performance.now()
    try {
      const tr = m.Transformer.fromSvg(f)
      // WebAssembly: the async methods, which run on a thread of each
      // build's pool (as bench/wasm.mjs measures them).
      if (WASM) await (c.png ? tr.png() : tr.rawPixels())
      else c.png ? tr.pngSync() : tr.rawPixelsSync()
    } catch {}
    total += performance.now() - t
    if (c.files.length > 1) await new Promise(setImmediate)
  }
  return total
}

async function median(c, m) {
  await pass(m, c)
  const times = []
  const end = performance.now() + TIME
  while (performance.now() < end || times.length < 5) {
    times.push(await pass(m, c))
    await new Promise(setImmediate)
  }
  times.sort((a, b) => a - b)
  return times[times.length >> 1]
}

const names = Object.keys(libs)
const results = []
console.log(`| Case | ${names.join(' | ')} | ratio |`)
console.log(`| --- | ${names.map(() => '---:').join(' | ')} | ---: |`)
for (const [name, c] of Object.entries(cases)) {
  if (FILTER && !FILTER.test(name)) continue
  const row = { case: name, files: c.files.length }
  for (const lib of names) row[lib] = await median(c, libs[lib])
  const [a, b] = names.map((n) => row[n])
  results.push(row)
  const label = c.files.length > 1 ? `${name}, ${c.files.length} files` : name
  console.log(`| ${label} | ${names.map((n) => row[n].toFixed(2) + ' ms').join(' | ')} | ${(a / b).toFixed(2)} |`)
}
if (process.env.BENCH_JSON) writeFileSync(process.env.BENCH_JSON, JSON.stringify(results, null, 2))
process.exit(0)
