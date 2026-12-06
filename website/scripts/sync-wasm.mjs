#!/usr/bin/env node
// Copies what the live demo needs into public/, where VitePress serves it
// as is (at <base>wasm/ and <base>samples/):
//
// - the WebAssembly build (`npm run build:wasm` at the repository root):
//   napi-zig-image.wasm32-wasi-threads.wasm and its browser loaders;
// - browser.mjs, the package's browser entry, as napi-zig-image.mjs;
// - emnapi's ES modules (@emnapi/core, @emnapi/runtime, @emnapi/wasi-threads)
//   from the root node_modules;
// - the demo's sample images (test/fixtures and assets/samples).
//
// There is no bundler between these files, so bare specifiers ('@emnapi/core',
// '@hunghg255/napi-zig-image-wasm32-wasi-threads') are rewritten to relative paths, as
// test/browser/run.mjs does. The files go to wasm/<hash>/, a directory named
// after their content, so a new build never mixes with a cached old one;
// wasm/manifest.json names the directory and the sizes.
//
//   node scripts/sync-wasm.mjs        # warns and goes on without a wasm build
//   NZI_REQUIRE_WASM=1 node ...       # fails without one (CI)
//   NZI_WASM_DIR=/path node ...       # the build is somewhere else
import { createHash } from 'node:crypto'
import { copyFileSync, existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { gzipSync } from 'node:zlib'

const site = join(dirname(fileURLToPath(import.meta.url)), '..')
const repo = join(site, '..')
const buildDir = process.env.NZI_WASM_DIR || repo
const publicDir = join(site, 'public')
const PREFIX = 'napi-zig-image.wasm32-wasi-threads'

// --- samples ---------------------------------------------------------------
const SAMPLES = [
  [join(repo, 'test/fixtures/un-optimized.png'), 'fox.png'],
  [join(repo, 'test/fixtures/un-optimized.jpg'), 'fox.jpg'],
  [join(repo, 'test/fixtures/with-exif.jpg'), 'with-exif.jpg'],
  [join(repo, 'test/fixtures/input-debian.svg'), 'debian.svg'],
  [join(repo, 'test/fixtures/formats/rgb8-lzw.tiff'), 'rgb8-lzw.tiff'],
  [join(repo, 'test/fixtures/formats/rgb.hdr'), 'rgb.hdr'],
]
const samplesOut = join(publicDir, 'samples')
rmSync(samplesOut, { recursive: true, force: true })
mkdirSync(samplesOut, { recursive: true })
for (const [from, to] of SAMPLES) {
  if (existsSync(from)) copyFileSync(from, join(samplesOut, to))
  else console.warn(`sync-wasm: sample ${from} is missing`)
}
for (const name of readdirSync(join(site, 'assets/samples'))) copyFileSync(join(site, 'assets/samples', name), join(samplesOut, name))

// --- the wasm build ----------------------------------------------------------
const wasmOut = join(publicDir, 'wasm')
const wasmFile = join(buildDir, `${PREFIX}.wasm`)
if (!existsSync(wasmFile)) {
  const message = `sync-wasm: ${wasmFile} is missing (npm run build:wasm at the repository root); the demo will not run`
  if (process.env.NZI_REQUIRE_WASM) {
    console.error(message)
    process.exit(1)
  }
  console.warn(message)
  rmSync(wasmOut, { recursive: true, force: true })
  process.exit(0)
}

const emnapi = (pkg, file) => {
  // The root node_modules, else this site's (whichever installed emnapi).
  for (const base of [join(repo, 'node_modules'), join(site, 'node_modules')]) {
    const path = join(base, pkg, 'dist', file)
    if (existsSync(path)) return path
  }
  throw new Error(`sync-wasm: ${pkg}/dist/${file} not found: run npm ci at the repository root`)
}

const BARE = {
  '@hunghg255/napi-zig-image-wasm32-wasi-threads': `./${PREFIX}.browser.mjs`,
  '@emnapi/core': './emnapi-core.min.mjs',
  '@emnapi/runtime': './emnapi.min.mjs',
  '@emnapi/wasi-threads': './wasi-threads.min.mjs',
}
const resolveBare = (text) =>
  text.replace(/(\bfrom\s*|\bimport\s*\(?\s*)(['"])([^'"]+)\2/g, (whole, keyword, quote, name) =>
    BARE[name] ? `${keyword}${quote}${BARE[name]}${quote}` : whole,
  )

// [source, published name, rewrite bare specifiers?]
const FILES = [
  [wasmFile, `${PREFIX}.wasm`, false],
  [join(buildDir, `${PREFIX}.browser.mjs`), `${PREFIX}.browser.mjs`, true],
  [join(buildDir, `${PREFIX}.browser-load.mjs`), `${PREFIX}.browser-load.mjs`, true],
  [join(buildDir, `${PREFIX}.browser-worker.mjs`), `${PREFIX}.browser-worker.mjs`, true],
  [join(repo, 'browser.mjs'), 'napi-zig-image.mjs', true],
  [emnapi('@emnapi/core', 'emnapi-core.min.mjs'), 'emnapi-core.min.mjs', true],
  [emnapi('@emnapi/runtime', 'emnapi.min.mjs'), 'emnapi.min.mjs', true],
  [emnapi('@emnapi/wasi-threads', 'wasi-threads.min.mjs'), 'wasi-threads.min.mjs', true],
]

const contents = FILES.map(([from, name, rewrite]) => {
  if (!existsSync(from)) throw new Error(`sync-wasm: ${from} is missing`)
  const bytes = readFileSync(from)
  return [name, rewrite ? Buffer.from(resolveBare(bytes.toString('utf8'))) : bytes]
})
const hash = createHash('sha256')
for (const [name, bytes] of contents) hash.update(name).update(bytes)
const version = hash.digest('hex').slice(0, 12)

rmSync(wasmOut, { recursive: true, force: true })
mkdirSync(join(wasmOut, version), { recursive: true })
for (const [name, bytes] of contents) writeFileSync(join(wasmOut, version, name), bytes)

const wasmBytes = readFileSync(wasmFile)
const manifest = {
  dir: version,
  entry: `${version}/napi-zig-image.mjs`,
  wasmBytes: wasmBytes.length,
  wasmGzipBytes: gzipSync(wasmBytes, { level: 9 }).length,
  builtAt: statSync(wasmFile).mtime.toISOString(),
}
writeFileSync(join(wasmOut, 'manifest.json'), JSON.stringify(manifest, null, 2) + '\n')
console.log(`sync-wasm: wasm/${version}/ (${(manifest.wasmBytes / 1e6).toFixed(1)} MB, ${(manifest.wasmGzipBytes / 1e6).toFixed(1)} MB gzipped), ${readdirSync(samplesOut).length} samples`)
