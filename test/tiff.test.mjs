// TIFF with JPEG and CCITT compression against @napi-rs/image itself. The
// fixtures in fixtures/tiff were written by libtiff's tiffcp (and Pillow,
// for the JPEG strips without JPEGTables) from un-optimized.png;
// testfax4-g4.tiff is libtiff's test/images/testfax4.tiff.
//
// Group 4 decodes to the same bytes. JPEG strips and tiles go through a
// different JPEG decoder (mozjpeg here, zune-jpeg upstream), so they are
// compared with a tolerance. Modified Huffman, Group 3, old-style JPEG and
// YCbCr JPEG fail as upstream's do.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readdirSync } from 'node:fs'
import { join } from 'node:path'

import * as upstream from '@napi-rs/image'
import * as zig from '../index.mjs'
import { FIXTURES, fixture } from './helpers.mjs'

const TIFF_FIXTURES = readdirSync(join(FIXTURES, 'tiff')).sort()

function run(lib, input) {
  try {
    const t = new lib.Transformer(input)
    return { meta: t.metadataSync(), raw: t.rawPixelsSync() }
  } catch (e) {
    return { code: e.code, message: e.message }
  }
}

function maxDiff(a, b) {
  assert.equal(a.length, b.length, 'same length')
  let max = 0
  for (let i = 0; i < a.length; i++) max = Math.max(max, Math.abs(a[i] - b[i]))
  return max
}

for (const name of TIFF_FIXTURES) {
  test(`${name}: same metadata and pixels (or error) as @napi-rs/image`, () => {
    const input = fixture(join('tiff', name))
    const a = run(zig, input)
    const b = run(upstream, input)
    if (name.includes('jpeg') && a.raw && b.raw) {
      assert.deepEqual(a.meta, b.meta)
      const max = maxDiff(a.raw, b.raw)
      assert.ok(max <= 4, `max difference ${max}`)
    } else {
      assert.deepEqual(a, b)
    }
  })
}

test('the decoded files are the expected ones', () => {
  const ok = (name) => run(zig, fixture(join('tiff', name)))
  assert.deepEqual(ok('bw-g4.tiff').meta, { width: 157, height: 103, format: 'tiff', colorType: 0 })
  // Strips, tiles and fill order (ignored, as upstream does) decode alike.
  const g4 = ok('bw-g4.tiff').raw
  for (const name of ['bw-g4-strips.tiff', 'bw-g4-tiled.tiff']) assert.deepEqual(ok(name).raw, g4, name)
  assert.ok(g4.every((v) => v === 0 || v === 255))
  // JPEG: strips, tiles, planar and stand-alone strips are the same image
  // (each encoded on its own, so not to the same bytes).
  const jpeg = ok('rgb8-jpeg.tiff').raw
  for (const name of ['rgb8-jpeg-tiled.tiff', 'rgb8-jpeg-planar.tiff', 'rgb8-jpeg-notables.tiff']) {
    const max = maxDiff(ok(name).raw, jpeg)
    assert.ok(max <= 32, `${name}: max difference ${max}`)
  }
})

test('unsupported compressions and broken JPEG / Group 4 data fail as upstream', () => {
  const same = (input, what) => assert.deepEqual(run(zig, input), run(upstream, input), what)
  const withCompression = (name, value) => {
    const buf = Buffer.from(fixture(join('tiff', name)))
    // Patch the Compression entry (tag 259) of the first IFD in place.
    const ifd = buf.readUInt32LE(4)
    const n = buf.readUInt16LE(ifd)
    for (let i = 0; i < n; i++) {
      const at = ifd + 2 + i * 12
      if (buf.readUInt16LE(at) === 259) buf.writeUInt16LE(value, at + 8)
    }
    return buf
  }
  // Old-style JPEG, and the CCITT schemes the tiff crate does not decode.
  for (const [name, c] of [
    ['rgb8-jpeg.tiff', 6],
    ['gray8-jpeg.tiff', 6],
    ['bw-g4.tiff', 2],
    ['bw-g4.tiff', 3],
  ]) {
    same(withCompression(name, c), `${name} as compression ${c}`)
  }
  // Group 4 data cut short or damaged: the decoder's errors, or a short read.
  const g4 = fixture(join('tiff', 'bw-g4.tiff'))
  for (const len of [100, 400, 1000, g4.length >> 1]) {
    same(Buffer.concat([g4.subarray(0, len), Buffer.alloc(g4.length - len)]), `bw-g4 zeroed from ${len}`)
  }
  for (const at of [20, 60, 200, 700]) {
    const bad = Buffer.from(g4)
    bad[at] ^= 0x5a
    same(bad, `bw-g4 with byte ${at} flipped`)
  }
  // A JPEG strip that is not JPEG data fails in both.
  const jpeg = Buffer.from(fixture(join('tiff', 'gray8-jpeg.tiff')))
  jpeg.fill(0, 8, 400)
  const a = run(zig, jpeg)
  const b = run(upstream, jpeg)
  assert.ok(a.message && b.message, `${a.message} / ${b.message}`)
})
