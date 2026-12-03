// A port of upstream's packages/binding/__test__/transformer-svg.spec.mjs
// (AVA) to node:test: the issue #158 / #159 regressions for fromSvg().
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { fileURLToPath } from 'node:url'

import { Transformer } from '../index.mjs'
import { fixture } from './helpers.mjs'

const SVG = fixture('input-debian.svg')

function contentBox(raw, width, height) {
  let minX = width, minY = height, maxX = -1, maxY = -1
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      if (raw[(y * width + x) * 4 + 3] > 10) {
        if (x < minX) minX = x
        if (x > maxX) maxX = x
        if (y < minY) minY = y
        if (y > maxY) maxY = y
      }
    }
  }
  return { minX, minY, maxX, maxY }
}

const svg = (w, h) =>
  Buffer.from(`<svg width="${w}" height="${h}" viewBox="0 0 ${w} ${h}" xmlns="http://www.w3.org/2000/svg"><rect width="${w}" height="${h}" fill="black"/></svg>`)

test('SVG content fills the canvas, not just a corner (issue #159)', () => {
  const png = Transformer.fromSvg(SVG).pngSync()
  const { width, height } = new Transformer(png).metadataSync()
  const raw = Transformer.fromSvg(SVG).rawPixelsSync()
  const { maxX, maxY } = contentBox(raw, width, height)
  assert.ok(maxX > width * 0.6, `content right edge ${maxX} should reach past 60% of width ${width}`)
  assert.ok(maxY > height * 0.6, `content bottom edge ${maxY} should reach past 60% of height ${height}`)
})

test('SVG with fractional non-square size keeps aspect ratio (issue #159)', () => {
  const input = Buffer.from(
    `<svg width="0.6" height="1" viewBox="0 0 0.6 1" xmlns="http://www.w3.org/2000/svg"><circle cx="0.3" cy="0.5" r="0.3" fill="black"/></svg>`,
  )
  const png = Transformer.fromSvg(input).pngSync()
  const { width, height } = new Transformer(png).metadataSync()
  const raw = Transformer.fromSvg(input).rawPixelsSync()
  const { minX, minY, maxX, maxY } = contentBox(raw, width, height)
  const aspect = (maxX - minX + 1) / (maxY - minY + 1)
  assert.ok(aspect > 0.9 && aspect < 1.1, `circle bbox aspect ${aspect} should be ~1.0`)
})

test('degenerate sub-pixel SVG does not silently render blank (issue #159)', () => {
  const input = Buffer.from(
    `<svg width="1e-39" height="1e-39" viewBox="0 0 1 1" xmlns="http://www.w3.org/2000/svg"><rect width="1" height="1" fill="black"/></svg>`,
  )
  let raw
  try {
    raw = Transformer.fromSvg(input).rawPixelsSync()
  } catch {
    return // errored on degenerate size (acceptable)
  }
  let hasContent = false
  for (let i = 3; i < raw.length; i += 4) if (raw[i] > 10) hasContent = true
  assert.ok(hasContent, 'render must not be fully blank/transparent')
})

test('thin high-aspect-ratio SVG renders without exploding the raster (issue #159)', () => {
  const png = Transformer.fromSvg(svg(10, 4000)).pngSync()
  const { width, height } = new Transformer(png).metadataSync()
  assert.ok(width * height < 5_000_000, `raster ${width}x${height} should stay bounded`)
  assert.ok(height > width * 100, `aspect ratio ${width}x${height} should be preserved as tall/thin`)
})

test('oversized SVG errors cleanly instead of OOM (issue #159)', () => {
  assert.throws(() => Transformer.fromSvg(svg(20000, 20000)), {
    message: 'SVG raster size out of range: source 20000x20000 scaled by 1',
  })
})

test('SVG with a sub-pixel axis renders instead of being rejected (issue #159)', () => {
  const png = Transformer.fromSvg(svg(0.5, 2000)).pngSync()
  const { width, height } = new Transformer(png).metadataSync()
  assert.ok(width >= 1, `sub-pixel width should clamp to >=1px, got ${width}`)
  assert.equal(height, 2000)
})

test('SVG size guard cannot be bypassed by rounding (issue #159)', () => {
  assert.throws(() => Transformer.fromSvg(svg(1.5, 178955968)), {
    message: 'SVG raster size out of range: source 1.5x178955970 scaled by 1',
  })
})

test('SVG with a sub-pixel short axis errors instead of rendering blank (issue #159)', () => {
  assert.throws(() => Transformer.fromSvg(svg(2000, 0.1)), {
    message: 'SVG raster size out of range: source 2000x0.1 scaled by 1',
  })
})

test('near-1000 fractional SVG is not needlessly upscaled (issue #159)', () => {
  const png = Transformer.fromSvg(svg(999.6, 999.6)).pngSync()
  const { width, height } = new Transformer(png).metadataSync()
  assert.equal(width, 1000)
  assert.equal(height, 1000)
})

test('semi-transparent SVG background is straight (demultiplied) RGBA (issue #159)', () => {
  const input = Buffer.from('<svg width="2" height="2" xmlns="http://www.w3.org/2000/svg"></svg>')
  const px = Transformer.fromSvg(input, 'rgba(10, 20, 30, .8)').rawPixelsSync().slice(0, 4)
  assert.equal(px[3], 204)
  assert.ok(Math.abs(px[0] - 10) <= 1, `R should be straight ~10, got ${px[0]}`)
  assert.ok(Math.abs(px[1] - 20) <= 1, `G should be straight ~20, got ${px[1]}`)
  assert.ok(Math.abs(px[2] - 30) <= 1, `B should be straight ~30, got ${px[2]}`)
})

test('SVG input reports format "svg" (#158)', () => {
  assert.equal(Transformer.fromSvg(SVG).metadataSync().format, 'svg')
})

test('SVG metadata() reflects pending resize (#158)', () => {
  const expected = new Transformer(Transformer.fromSvg(SVG).resize(300).pngSync()).metadataSync()
  const meta = Transformer.fromSvg(SVG).resize(300).metadataSync()
  assert.equal(meta.width, 300)
  assert.ok(meta.height > 0)
  assert.equal(meta.width, expected.width)
  assert.equal(meta.height, expected.height)
})

// Not upstream: fromSvg() renders on the calling thread, so worker threads
// render at the same time; the font and glyph caches are shared.
test('fromSvg renders text on several worker threads at once', async () => {
  const { Worker } = await import('node:worker_threads')
  const src = `
    const { parentPort } = require('node:worker_threads')
    const { Transformer } = require(${JSON.stringify(fileURLToPath(new URL('../index.js', import.meta.url)))})
    const svg = '<svg xmlns="http://www.w3.org/2000/svg" width="300" height="60"><text x="5" y="40" font-size="30">Concurrent glyphs 0123</text></svg>'
    let sum = 0
    for (let i = 0; i < 20; i++) sum += Transformer.fromSvg(svg).rawPixelsSync().reduce((a, v) => a + v, 0)
    parentPort.postMessage(sum)
  `
  const sums = await Promise.all(
    Array.from({ length: 4 }, () => new Promise((resolve, reject) => {
      const w = new Worker(src, { eval: true })
      w.once('message', resolve)
      w.once('error', reject)
    })),
  )
  assert.ok(sums.every((s) => s === sums[0]), `every worker renders the same pixels: ${sums}`)
})
