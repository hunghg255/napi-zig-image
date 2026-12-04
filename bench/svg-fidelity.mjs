// The SVG fidelity measurement behind the README's Fidelity table: renders
// every SVG under a directory with @napi-rs/image (the reference) and with
// this package, and classifies each picture by the share of pixels whose
// largest premultiplied channel difference is above 32 (match < 0.1%,
// close < 1%, near < 5%, else differs).
//
//   node bench/svg-fidelity.mjs refs <svg-dir> <cache-dir>
//   node bench/svg-fidelity.mjs compare <svg-dir> <cache-dir> [results.json] [--only=<subdir>]
//
// `refs` renders the references into <cache-dir> (resumable; one process
// per file with a 30 s limit, as upstream crashes or hangs on a few
// files). `compare` renders with ./index.js the same way and prints a table
// per directory. Both pass the environment on, so FONTCONFIG_FILE selects
// the fonts on both sides (Linux), for example the fonts of resvg's test
// suite (see bench/README.md).
import { spawn } from 'node:child_process'
import { readFileSync, writeFileSync, readdirSync, statSync, mkdirSync, existsSync, mkdtempSync, rmSync } from 'node:fs'
import { join, relative, dirname, resolve } from 'node:path'
import { deflateSync, inflateSync } from 'node:zlib'
import { tmpdir, availableParallelism } from 'node:os'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const [mode, rootArg, cacheArg, outArg] = process.argv.slice(2)

// Child mode: render one file with a module and write int32 w, int32 h, RGBA.
if (mode === 'render-one') {
  const [, , , which, input, output] = process.argv
  const mod = await import(which === 'ref' ? '@napi-rs/image' : resolve(here, '../index.js'))
  const { Transformer } = mod.Transformer ? mod : mod.default
  try {
    const t = Transformer.fromSvg(readFileSync(input))
    const { width, height } = t.metadataSync()
    const raw = t.rawPixelsSync()
    const h = Buffer.alloc(8)
    h.writeInt32LE(width, 0)
    h.writeInt32LE(height, 4)
    writeFileSync(output, deflateSync(Buffer.concat([h, raw]), { level: 1 }))
  } catch (e) {
    writeFileSync(output + '.err', String(e.message))
  }
  process.exit(0)
}

if (!['refs', 'compare'].includes(mode) || !rootArg || !cacheArg) {
  console.error('usage: node bench/svg-fidelity.mjs refs|compare <svg-dir> <cache-dir> [results.json] [--only=<subdir>]')
  process.exit(2)
}
const root = resolve(rootArg)
const cache = resolve(cacheArg)
const only = process.argv.find((a) => a.startsWith('--only='))?.slice(7)
const files = []
const walk = (d) => {
  for (const n of readdirSync(d).sort()) {
    const p = join(d, n)
    if (statSync(p).isDirectory()) walk(p)
    else if (n.endsWith('.svg')) files.push(p)
  }
}
walk(only ? join(root, only) : root)

function run(which, input, output) {
  return new Promise((done) => {
    const child = spawn(process.execPath, [fileURLToPath(import.meta.url), 'render-one', which, input, output], { stdio: 'ignore' })
    const timer = setTimeout(() => child.kill('SIGKILL'), 30000)
    child.on('exit', () => {
      clearTimeout(timer)
      if (!existsSync(output) && !existsSync(output + '.err')) writeFileSync(output + '.err', 'crashed or timed out')
      done()
    })
  })
}

async function pool(items, fn) {
  let next = 0
  const workers = Array.from({ length: Math.max(1, availableParallelism() - 1) }, async () => {
    while (next < items.length) await fn(items[next++])
  })
  await Promise.all(workers)
}

function load(base) {
  for (const e of [base + '.err', base.replace(/\.raw\.z$/, '.err')]) if (existsSync(e)) return { err: readFileSync(e, 'utf8') }
  if (!existsSync(base)) return null
  const b = inflateSync(readFileSync(base))
  return { w: b.readInt32LE(0), h: b.readInt32LE(4), raw: b.subarray(8) }
}

export function diff(a, b) {
  let bad = 0
  const n = a.length / 4
  for (let i = 0; i < a.length; i += 4) {
    const aa = a[i + 3], ba = b[i + 3]
    let m = Math.abs(aa - ba)
    for (let c = 0; c < 3 && m <= 32; c++) {
      const d = Math.abs(Math.round((a[i + c] * aa) / 255) - Math.round((b[i + c] * ba) / 255))
      if (d > m) m = d
    }
    if (m > 32) bad++
  }
  return bad / n
}

if (mode === 'refs') {
  await pool(files, async (f) => {
    const base = join(cache, relative(root, f)) + '.raw.z'
    if (existsSync(base) || existsSync(base + '.err')) return
    mkdirSync(dirname(base), { recursive: true })
    await run('ref', f, base)
  })
  process.exit(0)
}

const tmp = mkdtempSync(join(tmpdir(), 'svg-fidelity-'))
const results = []
await pool(files, async (f) => {
  const rel = relative(root, f)
  const ref = load(join(cache, rel) + '.raw.z')
  if (!ref) return
  const out = join(tmp, rel.replaceAll('/', '__')) + '.raw.z'
  await run('zig', f, out)
  const got = load(out)
  let status, bad
  if (ref.err || got.err) status = ref.err && got.err ? 'both-error' : ref.err ? 'ref-error' : 'got-error'
  else if (ref.w !== got.w || ref.h !== got.h) status = 'size'
  else {
    bad = diff(ref.raw, got.raw)
    status = bad < 0.001 ? 'match' : bad < 0.01 ? 'close' : bad < 0.05 ? 'near' : 'differs'
  }
  results.push({ file: rel, status, bad })
})
rmSync(tmp, { recursive: true, force: true })
results.sort((a, b) => (a.file < b.file ? -1 : 1))
if (outArg && !outArg.startsWith('--')) writeFileSync(outArg, JSON.stringify(results, null, 1))

const keys = ['match', 'close', 'near', 'differs', 'size', 'got-error', 'ref-error', 'both-error']
const groups = new Map()
for (const r of results) {
  const g = r.file.split('/')[0]
  if (!groups.has(g)) groups.set(g, {})
  const v = groups.get(g)
  v[r.status] = (v[r.status] || 0) + 1
}
const total = {}
for (const r of results) total[r.status] = (total[r.status] || 0) + 1
console.log(`| directory | files | ${keys.join(' | ')} |`)
console.log(`| --- | ---: | ${keys.map(() => '---:').join(' | ')} |`)
for (const [g, v] of groups) console.log(`| ${g} | ${Object.values(v).reduce((a, b) => a + b, 0)} | ${keys.map((k) => v[k] || 0).join(' | ')} |`)
console.log(`| total | ${results.length} | ${keys.map((k) => total[k] || 0).join(' | ')} |`)
