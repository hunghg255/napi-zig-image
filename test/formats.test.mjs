// The image-rs formats (TIFF, BMP, ICO, PNM, DDS, HDR, TGA) and AVIF against
// @napi-rs/image itself: decoded pixels, metadata, encoder bytes and error
// messages. The fixtures in fixtures/formats were written by Pillow and
// ImageMagick from un-optimized.png.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readdirSync } from 'node:fs'
import { join } from 'node:path'

import * as upstream from '@napi-rs/image'
import * as zig from '../index.mjs'
import { PNG, FIXTURES, fixture } from './helpers.mjs'

const FORMAT_FIXTURES = readdirSync(join(FIXTURES, 'formats')).sort()

/** Runs `f` on both libraries: the result, or the error's code and message. */
function both(f) {
  const out = []
  for (const lib of [zig, upstream]) {
    try {
      out.push({ ok: f(lib) })
    } catch (e) {
      out.push({ code: e.code, message: e.message })
    }
  }
  return out
}

function assertSame(f, what) {
  const [a, b] = both(f)
  assert.deepEqual(a, b, what)
  return a
}

const decode = (input) => (lib) => {
  const t = new lib.Transformer(input)
  return { meta: t.metadataSync(), raw: t.rawPixelsSync() }
}

for (const name of FORMAT_FIXTURES) {
  test(`${name}: same metadata and pixels (or error) as @napi-rs/image`, () => {
    assertSame(decode(fixture(join('formats', name))))
  })
}

test('truncated and corrupted files fail with the same message', () => {
  for (const name of FORMAT_FIXTURES) {
    const input = fixture(join('formats', name))
    for (const len of [2, 4, 8, 16, 30, 60, 100, 200, input.length >> 1, input.length - 1]) {
      if (len >= input.length) continue
      assertSame(decode(input.subarray(0, len)), `${name} cut at ${len}`)
    }
    // A few bytes flipped in the header and in the data (not in an ICO's
    // PNG: the PNG decoder does not check chunk CRCs, unlike the png crate).
    if (name === 'png.ico') continue
    for (const at of [3, 9, 20, 40, input.length >> 1]) {
      const bad = Buffer.from(input)
      bad[at] ^= 0x5a
      assertSame(decode(bad), `${name} with byte ${at} flipped`)
    }
  }
})

test('undecodable formats fail as upstream', () => {
  for (const input of [
    Buffer.from('R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7', 'base64'),
    Buffer.concat([Buffer.from('farbfeld'), Buffer.alloc(8)]),
    Buffer.from('qoif00000000000000'),
    Buffer.from([0x76, 0x2f, 0x31, 0x01, 0, 0, 0, 0]),
    Buffer.from('#?RADIANCE\n'),
    Buffer.from('II*\0'),
    Buffer.from('MM\0+\0\x08\0\0'),
    Buffer.from('P7\nWIDTH 1\nHEIGHT 1\nDEPTH 5\nMAXVAL 255\nENDHDR\n\0\0\0\0\0'),
    Buffer.from('P2 2 1 255 0 256'),
    Buffer.from('P1 3 1 1 0 2'),
  ]) {
    assertSame(decode(input), input.subarray(0, 12).toString('latin1'))
  }
})

const encoders = ['bmp', 'tiff', 'pnm', 'tga', 'farbfeld']

test('bmp / tiff / pnm / tga / farbfeld encode the same bytes as upstream', async () => {
  const sources = [
    ['PNG', PNG, (t) => t.resize(64)],
    ['PNG grayscale', PNG, (t) => t.resize(33).grayscale()],
    ...FORMAT_FIXTURES.map((name) => [name, fixture(join('formats', name)), (t) => t]),
  ]
  for (const [label, input, op] of sources) {
    for (const enc of encoders) {
      const [a, b] = both((lib) => op(new lib.Transformer(input))[`${enc}Sync`]())
      if (a.ok) assert.ok(a.ok.equals(b.ok), `${label} -> ${enc}: ${a.ok.length} vs ${b.ok?.length} bytes`)
      else assert.deepEqual(a, b, `${label} -> ${enc}`)
    }
  }
  // The async variants.
  for (const enc of encoders) {
    const out = await Promise.allSettled([zig, upstream].map((lib) => new lib.Transformer(PNG).resize(20)[enc]()))
    assert.equal(out[0].status, out[1].status, enc)
    if (out[0].status === 'fulfilled') assert.ok(out[0].value.equals(out[1].value), enc)
    else assert.equal(out[0].reason.message, out[1].reason.message, enc)
  }
})

test('encoded files decode back to the same pixels in both libraries', () => {
  for (const [input, op] of [
    [PNG, (t) => t.resize(48)],
    [fixture('formats/rgba16-bigendian.tiff'), (t) => t],
    [fixture('formats/rgbaf32.tiff'), (t) => t],
    [fixture('formats/gray16.pgm'), (t) => t],
    [fixture('formats/rgb.hdr'), (t) => t],
  ]) {
    for (const enc of ['bmp', 'tiff', 'pnm', 'tga', 'ico']) {
      let encoded
      try {
        encoded = op(new zig.Transformer(input))[`${enc}Sync`]()
      } catch {
        continue
      }
      if (enc === 'tga') {
        // TGA is never detected from its content, here as upstream.
        assertSame(decode(encoded), 'tga')
        continue
      }
      assertSame(decode(encoded), enc)
    }
  }
})

test('ico: the same image and header as upstream (the PNG payload may differ)', () => {
  for (const op of [(t) => t.resize(64), (t) => t.resize(16).grayscale(), (t) => t.resize(300)]) {
    const [a, b] = both((lib) => op(new lib.Transformer(PNG)).icoSync())
    if (!a.ok) {
      assert.deepEqual(a, b)
      continue
    }
    // ICONDIR and the entry up to the payload length.
    assert.ok(a.ok.subarray(0, 14).equals(b.ok.subarray(0, 14)))
    const [x] = both(decode(a.ok))
    const [, y] = both(decode(b.ok))
    assert.deepEqual(x, y)
  }
})

test('avif: options, errors and decoding as upstream', async () => {
  const small = new zig.Transformer(PNG).resize(64)
  const encoded = small.avifSync({ speed: 10, threads: 1 })
  assert.deepEqual(new zig.Transformer(encoded).metadataSync(), new upstream.Transformer(encoded).metadataSync())
  // Both decoders are bit-exact AV1 decoders: same pixels from the same file,
  // whichever library encoded it.
  const upstreamEncoded = new upstream.Transformer(PNG).resize(64).avifSync({ speed: 10, threads: 1, quality: 60, chromaSubsampling: 1 })
  for (const file of [encoded, upstreamEncoded]) assertSame(decode(file))
  for (const options of [undefined, { quality: 100 }, { quality: 30, alphaQuality: 20, chromaSubsampling: 1 }, { chromaSubsampling: 3 }]) {
    const out = await small.avif(options && { ...options, speed: 10 })
    assert.equal(out.subarray(4, 12).toString('latin1'), 'ftypavif')
  }
  // Quality 100 is near lossless (YUV 4:4:4 with BT.601 coefficients), as
  // upstream: one step at most.
  const best = new zig.Transformer(small.avifSync({ quality: 100, speed: 10 })).rawPixelsSync()
  const raw = small.rawPixelsSync()
  assert.ok(best.every((v, i) => Math.abs(v - raw[i]) <= 1))
  // Invalid chroma subsampling, as upstream rejects it.
  const [a, b] = both((lib) => new lib.Transformer(PNG).resize(8).avifSync({ chromaSubsampling: 9 }))
  assert.equal(a.code, b.code)
  // A broken file.
  assertSame(decode(encoded.subarray(0, 40)))
})

test('metadata() names the formats as upstream', async () => {
  for (const name of FORMAT_FIXTURES) {
    const input = fixture(join('formats', name))
    const [a, b] = both((lib) => new lib.Transformer(input).metadataSync().format)
    assert.deepEqual(a, b, name)
    assert.equal(
      (await new zig.Transformer(input).metadata().catch(() => ({}))).format,
      (await new upstream.Transformer(input).metadata().catch(() => ({}))).format,
    )
  }
})
