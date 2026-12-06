// Browser smoke test of the WebAssembly build: `npm run test:browser`
// (after `npm run build:wasm`).
//
// Serves the repository over HTTP with cross-origin isolation headers (the
// threaded build needs SharedArrayBuffer), lays the package out as it is
// published - '@hunghg255/napi-zig-image' is browser.mjs, and its wasm package
// '@hunghg255/napi-zig-image-wasm32-wasi-threads' is the build's files - and opens
// test/browser/index.html in headless Chromium through Playwright; its
// worker resizes and encodes an image (test/browser/worker.mjs). Bare
// specifiers are rewritten to paths, as a bundler's dev server does.
//
// Playwright is not a dependency: `npm install --no-save playwright &&
// npx playwright install chromium`. Without it the test is skipped.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createServer } from 'node:http'
import { existsSync, readFileSync, statSync } from 'node:fs'
import { createRequire } from 'node:module'
import { extname, join, normalize, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

const require = createRequire(import.meta.url)
const root = join(fileURLToPath(import.meta.url), '..', '..', '..')
const WASM_PACKAGE = '@hunghg255/napi-zig-image-wasm32-wasi-threads'
const entry = join(root, 'napi-zig-image.wasm32-wasi-threads.browser.mjs')

let playwright = null
try {
  playwright = require('playwright')
} catch {}

const BARE = {
  '@hunghg255/napi-zig-image': '/browser.mjs',
  [WASM_PACKAGE]: '/napi-zig-image.wasm32-wasi-threads.browser.mjs',
  '@emnapi/core': '/node_modules/@emnapi/core/dist/emnapi-core.mjs',
  '@emnapi/runtime': '/node_modules/@emnapi/runtime/dist/emnapi.mjs',
  '@emnapi/wasi-threads': '/node_modules/@emnapi/wasi-threads/dist/wasi-threads.mjs',
}
const resolveBare = (text) =>
  text.replace(/(\bfrom\s*|\bimport\s*\(?\s*)(['"])([^'"]+)\2/g, (whole, keyword, quote, name) =>
    BARE[name] ? `${keyword}${quote}${BARE[name]}${quote}` : whole,
  )

const TYPES = { '.html': 'text/html', '.mjs': 'text/javascript', '.js': 'text/javascript', '.wasm': 'application/wasm', '.png': 'image/png' }

function startServer() {
  const server = createServer((request, response) => {
    const url = new URL(request.url, 'http://localhost')
    const file = normalize(join(root, decodeURIComponent(url.pathname)))
    if (!file.startsWith(root + sep) || !existsSync(file) || !statSync(file).isFile()) {
      response.writeHead(404).end('not found')
      return
    }
    response.writeHead(200, {
      'Content-Type': TYPES[extname(file)] ?? 'application/octet-stream',
      // Cross-origin isolation: required for SharedArrayBuffer.
      'Cross-Origin-Opener-Policy': 'same-origin',
      'Cross-Origin-Embedder-Policy': 'require-corp',
      'Cache-Control': 'no-store',
    })
    const body = readFileSync(file)
    response.end(extname(file) === '.mjs' ? resolveBare(body.toString('utf8')) : body)
  })
  return new Promise((done) => server.listen(0, '127.0.0.1', () => done(server)))
}

const skip = !playwright ? 'playwright is not installed' : !existsSync(entry) ? 'the wasm build is missing (npm run build:wasm)' : false

test('the WebAssembly build in Chromium: resize and encode in a worker', { skip, timeout: 180_000 }, async () => {
  const server = await startServer()
  const browser = await playwright.chromium.launch()
  const problems = []
  try {
    const page = await browser.newPage()
    page.on('pageerror', (err) => problems.push(String(err)))
    page.on('console', (message) => message.type() === 'error' && problems.push(message.text()))
    await page.goto(`http://127.0.0.1:${server.address().port}/test/browser/index.html`)
    await page.waitForFunction(() => window.__result, null, { timeout: 120_000 })
    const result = await page.evaluate(() => window.__result)
    assert.equal(result.ok, true, `${result.error}\n${problems.join('\n')}`)
    assert.equal(result.isolated, true, 'the page must be cross-origin isolated')
    assert.equal(result.target, 'wasm32-wasi')
    assert.deepEqual(result.metadata, { width: 1024, height: 681, format: 'png', colorType: 3 })
    assert.ok(result.webp.magic && result.webp.length > 1000, JSON.stringify(result.webp))
    assert.ok(result.jpeg.magic && result.jpeg.length > 1000, JSON.stringify(result.jpeg))
    assert.ok(result.png.magic && result.png.length > 100, JSON.stringify(result.png))
    assert.deepEqual(result.avif, [32, 64, 96, 128])
    assert.deepEqual(result.decoded, { width: 256, height: 170, format: 'webp', colorType: 2 })
  } catch (err) {
    err.message += `\n${problems.join('\n')}`
    throw err
  } finally {
    await browser.close()
    server.close()
  }
})
