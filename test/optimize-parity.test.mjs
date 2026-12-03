// The standalone optimizers against @napi-rs/image itself.
// losslessCompressPng and pngQuantize are ports of the same algorithms
// (oxipng 10.2 on libdeflate, upstream's own quantizer), so their output
// is expected byte for byte. compressJpeg's lossless path is the same
// mozjpeg transcode; its lossy path re-encodes with mozjpeg instead of
// image-rs, so it is held to decodability and size.
import { test } from 'node:test'
import assert from 'node:assert/strict'

import sharp from 'sharp'
import * as upstream from '@napi-rs/image'
import * as zig from '../index.mjs'
import { PNG, JPEG, WITH_EXIF_JPG, fixture } from './helpers.mjs'

const GAMA = fixture('image-with-gama.png')

// Inputs of every PNG color type, bit depth and interlacing, made by sharp
// from the RGBA fixture.
const base = () => sharp(PNG).resize(160)
const corpus = {
  'un-optimized.png (RGBA)': PNG,
  'image-with-gama.png (RGB, gAMA)': GAMA,
  'palette 64': await base().png({ palette: true, colors: 64 }).toBuffer(),
  'palette 4, no dither': await base().png({ palette: true, colors: 4, dither: 0 }).toBuffer(),
  'palette 200, interlaced': await base().png({ palette: true, colors: 200, progressive: true }).toBuffer(),
  gray: await base().grayscale().png().toBuffer(),
  'gray interlaced': await base().grayscale().png({ progressive: true }).toBuffer(),
  'RGBA 16-bit': await base().toColourspace('rgb16').png().toBuffer(),
  'RGB interlaced': await base().removeAlpha().png({ progressive: true }).toBuffer(),
  'black and white': await base().flatten({ background: '#fff' }).grayscale().threshold(128).png().toBuffer(),
  'flat, translucent': await sharp({ create: { width: 40, height: 30, channels: 4, background: { r: 10, g: 20, b: 30, alpha: 0.5 } } }).png().toBuffer(),
  '1x1': await sharp({ create: { width: 1, height: 1, channels: 3, background: '#f00' } }).png().toBuffer(),
}

// Decoded as 16-bit RGBA, whatever the color type.
const rgba16 = (buf) => sharp(buf).ensureAlpha().toColourspace('rgb16').raw({ depth: 'ushort' }).toBuffer()
const pixels = (buf) => new zig.Transformer(buf).rawPixelsSync()

const losslessOptions = [
  undefined,
  { strip: true },
  { strip: false },
  { filter: [zig.PngRowFilter.None] },
  { filter: [zig.PngRowFilter.Paeth, zig.PngRowFilter.Sub] },
  { colorTypeReduction: false },
  { paletteReduction: false, bitDepthReduction: false },
  { grayscaleReduction: false },
  { idatRecoding: false },
  { force: true },
]

test('losslessCompressPng: byte-identical to upstream, pixels unchanged', async () => {
  for (const [name, input] of Object.entries(corpus)) {
    const before = await rgba16(input)
    for (const options of losslessOptions) {
      const label = `${name} ${JSON.stringify(options)}`
      const ours = zig.losslessCompressPngSync(input, options)
      const theirs = upstream.losslessCompressPngSync(input, options)
      assert.ok(ours.equals(theirs), `${label}: ${ours.length} B vs upstream ${theirs.length} B`)
      if (!options?.force) assert.ok(ours.length <= input.length, label)
      assert.ok((await rgba16(ours)).equals(before), `${label}: pixels changed`)
    }
  }
})

test('losslessCompressPng: size against upstream on the fixtures', (t) => {
  for (const input of [PNG, GAMA]) {
    const ours = zig.losslessCompressPngSync(input).length
    const theirs = upstream.losslessCompressPngSync(input).length
    t.diagnostic(`${input.length} B -> ${ours} B (upstream ${theirs} B, ratio ${(ours / theirs).toFixed(4)})`)
    assert.equal(ours, theirs)
  }
})

test('losslessCompressPng: async matches sync', async () => {
  const sync = zig.losslessCompressPngSync(PNG)
  assert.ok((await zig.losslessCompressPng(PNG)).equals(sync))
  assert.ok((await zig.losslessCompressPng(new Uint8Array(PNG))).equals(sync))
})

test('losslessCompressPng: the same errors as upstream', async () => {
  const crc = Buffer.from(PNG)
  crc[30] ^= 1
  const cases = {
    'a JPEG': JPEG,
    truncated: PNG.subarray(0, 5000),
    empty: Buffer.alloc(0),
    'bad CRC': crc,
  }
  for (const [name, input] of Object.entries(cases)) {
    const err = (fn) => {
      try {
        fn()
      } catch (e) {
        return { code: e.code, message: e.message }
      }
      return null
    }
    const theirs = err(() => upstream.losslessCompressPngSync(input))
    assert.ok(theirs, name)
    assert.deepEqual(err(() => zig.losslessCompressPngSync(input)), theirs, name)
    await assert.rejects(() => zig.losslessCompressPng(input), theirs, name)
  }
  // fixErrors skips the CRC checks.
  assert.ok(zig.losslessCompressPngSync(crc, { fixErrors: true }).equals(upstream.losslessCompressPngSync(crc, { fixErrors: true })))
  assert.throws(() => zig.losslessCompressPngSync(PNG, { filter: [7] }), {
    code: 'InvalidArg',
    message: 'value `7` does not match any variant of enum `PngRowFilter`',
  })
})

test('compressJpeg: lossless transcoding is byte-identical to upstream', () => {
  for (const input of [JPEG, WITH_EXIF_JPG]) {
    for (const options of [undefined, { quality: 100 }, { optimizeScans: false }]) {
      const ours = zig.compressJpegSync(input, options)
      assert.ok(ours.equals(upstream.compressJpegSync(input, options)), JSON.stringify(options))
      assert.ok(ours.length < input.length)
    }
  }
})

test('compressJpeg: lossy re-encode is a smaller, decodable JPEG', async (t) => {
  for (const quality of [1, 50, 75, 90]) {
    const ours = await zig.compressJpeg(JPEG, { quality })
    const theirs = upstream.compressJpegSync(JPEG, { quality })
    const meta = new zig.Transformer(ours).metadataSync()
    assert.equal(meta.format, 'jpeg')
    assert.equal(meta.width, 1024)
    assert.equal(meta.height, 678)
    assert.ok(ours.length < JPEG.length)
    t.diagnostic(`q${quality}: ${ours.length} B (upstream ${theirs.length} B, ratio ${(ours.length / theirs.length).toFixed(3)})`)
    // mozjpeg's trellis quantization: smaller than image-rs at the same quality.
    assert.ok(ours.length < theirs.length * 1.05, `q${quality}`)
  }
  // EXIF is dropped on both paths, as upstream.
  assert.equal(new zig.Transformer(zig.compressJpegSync(WITH_EXIF_JPG)).metadataSync(true).exif, undefined)
  assert.equal(new zig.Transformer(zig.compressJpegSync(WITH_EXIF_JPG, { quality: 80 })).metadataSync(true).exif, undefined)
})

test('compressJpeg: the same errors as upstream', () => {
  const err = (fn) => {
    try {
      fn()
    } catch (e) {
      return { code: e.code, message: e.message }
    }
    return null
  }
  for (const input of [PNG, Buffer.from([1, 2, 3]), Buffer.alloc(0), JPEG.subarray(0, 1000)]) {
    assert.deepEqual(err(() => zig.compressJpegSync(input)), err(() => upstream.compressJpegSync(input)))
  }
  for (const input of [PNG, Buffer.from([1, 2, 3])]) {
    assert.deepEqual(err(() => zig.compressJpegSync(input, { quality: 75 })), err(() => upstream.compressJpegSync(input, { quality: 75 })))
  }
})

// Each upstream call takes about a second on the fixtures: a short list.
const quantizeCases = [
  ['un-optimized.png', PNG, {}],
  ['un-optimized.png', PNG, { maxQuality: 75 }],
  ['un-optimized.png', PNG, { speed: 10, posterization: 2 }],
  ['un-optimized.png', PNG, { colors: 16, minQuality: 0 }],
  ['image-with-gama.png', GAMA, { speed: 5, maxQuality: 1, minQuality: 1 }],
  ['image-with-gama.png', GAMA, { mergeDown: true, minQuality: 50 }],
  ['palette 64', corpus['palette 64'], {}],
  ['RGBA 16-bit', corpus['RGBA 16-bit'], { speed: 1 }],
  ['gray', corpus.gray, {}],
  ['flat, translucent', corpus['flat, translucent'], { colors: 1 }],
]

const paletteSize = (png) => {
  // The PLTE chunk, if the output is indexed.
  let off = 8
  while (off < png.length) {
    const len = png.readUInt32BE(off)
    const type = png.toString('latin1', off + 4, off + 8)
    if (type === 'PLTE') return len / 3
    if (type === 'IDAT') return null
    off += 12 + len
  }
  return null
}

test('pngQuantize: byte-identical to upstream, within the palette bounds', async () => {
  for (const [name, input, options] of quantizeCases) {
    const label = `${name} ${JSON.stringify(options)}`
    const ours = await zig.pngQuantize(input, options)
    const theirs = upstream.pngQuantizeSync(input, options)
    assert.ok(ours.equals(theirs), `${label}: ${ours.length} B vs upstream ${theirs.length} B`)
    if (options.colors === undefined) assert.ok(ours.length <= input.length, label)
    const meta = new zig.Transformer(ours).metadataSync()
    const inMeta = new zig.Transformer(input).metadataSync()
    assert.deepEqual([meta.width, meta.height], [inMeta.width, inMeta.height], label)
    const n = paletteSize(ours)
    if (n !== null) {
      const limit = options.colors ?? 256
      assert.ok(n >= 1 && n <= Math.max(limit, 2), `${label}: ${n} colors`)
    }
    if (options.colors !== undefined && n === null) {
      // oxipng may store a tiny palette as gray or RGB: count the colors.
      const raw = await rgba16(ours)
      const set = new Set()
      for (let i = 0; i < raw.length; i += 8) set.add(raw.toString('hex', i, i + 8))
      assert.ok(set.size <= Math.max(options.colors, 2), `${label}: ${set.size} colors`)
    }
  }
})

test('pngQuantize: the quality gate', async () => {
  // A photo cannot reach quality 100 in 256 colors; upstream reports the
  // quality it got, the same number here.
  const err = (fn) => fn().then(
    () => null,
    (e) => ({ code: e.code, message: e.message }),
  )
  const ours = await err(() => zig.pngQuantize(PNG, { minQuality: 100, maxQuality: 100 }))
  assert.equal(ours.code, 'GenericFailure')
  assert.deepEqual(ours, await err(() => upstream.pngQuantize(PNG, { minQuality: 100, maxQuality: 100 })))
  // Few-color images are kept exactly (quality 100).
  const flat = corpus['flat, translucent']
  assert.ok((await rgba16(zig.pngQuantizeSync(flat, { minQuality: 100, maxQuality: 100 }))).equals(await rgba16(flat)))
})

test('the optimizers honor an aborted signal', async () => {
  const controller = new AbortController()
  controller.abort(new Error('stop'))
  await assert.rejects(() => zig.losslessCompressPng(PNG, undefined, controller.signal), /stop/)
  await assert.rejects(() => zig.compressJpeg(JPEG, undefined, controller.signal), /stop/)
  await assert.rejects(() => zig.pngQuantize(PNG, undefined, controller.signal), /stop/)
})
