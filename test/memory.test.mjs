// Long-running loops: every Transformer reports the memory it holds to the
// JS engine, so that the garbage collector collects them in time. Without
// that, the WebAssembly build failed with "Out of memory" after about 125
// rawPixels() of the Debian logo (10 MB of pixels each, 4 GiB of memory),
// and the native build grew to gigabytes of RSS.
import { test } from 'node:test'
import assert from 'node:assert/strict'

import { Transformer } from '../index.mjs'
import { PNG, fixture } from './helpers.mjs'

const SVG = fixture('input-debian.svg')
const RSS_LIMIT = 1536 << 20

test('fromSvg(...).rawPixels() in a loop does not run out of memory', async () => {
  let peak = 0
  for (let i = 0; i < 400; i++) {
    const pixels = await Transformer.fromSvg(SVG).rawPixels()
    assert.equal(pixels.length, 1600 * 1600 * 4)
    peak = Math.max(peak, process.memoryUsage().rss)
  }
  assert.ok(peak < RSS_LIMIT, `peak RSS ${peak >> 20} MiB`)
})

test('fromSvg(...).metadata() in a loop keeps memory bounded', async () => {
  // (No Buffer comes back: only the Transformers hold memory.)
  let peak = 0
  for (let i = 0; i < 400; i++) {
    await Transformer.fromSvg(SVG).metadata()
    peak = Math.max(peak, process.memoryUsage().rss)
  }
  assert.ok(peak < RSS_LIMIT, `peak RSS ${peak >> 20} MiB`)
})

test('a decode on the thread pool is reported too', async () => {
  // new Transformer() holds the 1.2 MB file; the 2.8 MB of pixels appear
  // in metadata()'s work, and its result reports them.
  let peak = 0
  for (let i = 0; i < 1000; i++) {
    const { width } = await new Transformer(PNG).metadata()
    assert.equal(width, 1024)
    peak = Math.max(peak, process.memoryUsage().rss)
  }
  assert.ok(peak < RSS_LIMIT, `peak RSS ${peak >> 20} MiB`)
})
