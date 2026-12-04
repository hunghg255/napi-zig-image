#!/usr/bin/env node
// Serves the built site (.vitepress/dist) the way GitHub Pages does: under
// /napi-zig-image/, `/page` answered by page.html, 404.html for the rest,
// and no Cross-Origin-Opener-Policy / -Embedder-Policy headers, so the demo
// has to go through coi-serviceworker as on the real host.
//
//   node scripts/serve.mjs [port]     (default 4173; PORT works too)
import { createServer } from 'node:http'
import { existsSync, readFileSync, statSync } from 'node:fs'
import { extname, join, normalize, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

const BASE = '/napi-zig-image/'
const dist = join(fileURLToPath(import.meta.url), '..', '..', '.vitepress', 'dist')
const port = Number(process.argv[2] || process.env.PORT || 4173)

const TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.webp': 'image/webp',
  '.wasm': 'application/wasm',
  '.woff2': 'font/woff2',
  '.xml': 'application/xml',
}

function resolve(pathname) {
  const file = normalize(join(dist, decodeURIComponent(pathname)))
  if (file !== dist && !file.startsWith(dist + sep)) return null
  for (const candidate of [file, `${file}.html`, join(file, 'index.html')]) {
    if (existsSync(candidate) && statSync(candidate).isFile()) return candidate
  }
  return null
}

createServer((request, response) => {
  const url = new URL(request.url, 'http://localhost')
  if (url.pathname === '/' || url.pathname === BASE.slice(0, -1)) {
    response.writeHead(302, { Location: BASE }).end()
    return
  }
  const file = url.pathname.startsWith(BASE) ? resolve(url.pathname.slice(BASE.length - 1)) : null
  const status = file ? 200 : 404
  const body = file ? readFileSync(file) : readFileSync(join(dist, '404.html'))
  response.writeHead(status, {
    'Content-Type': TYPES[extname(file ?? '.html')] ?? 'application/octet-stream',
    'Cache-Control': 'no-cache',
  })
  response.end(body)
}).listen(port, '127.0.0.1', () => console.log(`http://127.0.0.1:${port}${BASE}`))
