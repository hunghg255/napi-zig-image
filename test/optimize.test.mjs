// upstream's optimize.spec.mjs (AVIF is not ported yet).
import { test } from 'node:test'
import assert from 'node:assert/strict'

import { Transformer, losslessCompressPng, pngQuantize, compressJpeg } from '../index.mjs'
import { PNG, JPEG, fixture } from './helpers.mjs'

const GAMA = fixture('image-with-gama.png')
const todo = (name, why) => test(name, { todo: why })

// Width and height straight from the IHDR; also checks the signature.
function pngDimensions(buf) {
  const SIGNATURE = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
  for (let i = 0; i < SIGNATURE.length; i++) {
    if (buf[i] !== SIGNATURE[i]) throw new Error('not a PNG')
  }
  return { width: buf.readUInt32BE(16), height: buf.readUInt32BE(20) }
}

test('should be able to lossy optimize png image which has gama chunk', async () => {
  const dest = await pngQuantize(GAMA, { speed: 5, maxQuality: 1, minQuality: 1 })
  assert.ok(dest.length < GAMA.length, 'shrinks the actual gAMA input')
  assert.deepEqual(pngDimensions(dest), pngDimensions(GAMA), 'dimensions preserved')
})

test('should be able to lossless optimize png image', async () => {
  const dest = await losslessCompressPng(PNG)
  assert.ok(dest.length < PNG.length)
})

test('should be able to lossy optimize png image', async () => {
  const dest = await pngQuantize(PNG, { speed: 5, maxQuality: 1, minQuality: 1 })
  assert.ok(dest.length < PNG.length)
})

test('pngQuantize roundtrip preserves dimensions and shrinks file', async () => {
  const { width, height } = pngDimensions(PNG)
  const dest = await pngQuantize(PNG, { maxQuality: 75 })
  const out = pngDimensions(dest)
  assert.equal(out.width, width)
  assert.equal(out.height, height)
  assert.ok(dest.length < PNG.length)
  // The oxipng pass is applied (the bare palette encode is ~278k).
  assert.ok(dest.length < 270000, `expected recompressed < 270000, got ${dest.length}`)
})

test('pngQuantize shrinks the file at both low and high quality', async () => {
  const low = await pngQuantize(PNG, { maxQuality: 20, minQuality: 0 })
  const high = await pngQuantize(PNG, { maxQuality: 99, minQuality: 0 })
  assert.ok(low.length < PNG.length)
  assert.ok(high.length < PNG.length)
})

test('pngQuantize with default options does not throw on a real photo', async () => {
  const dest = await pngQuantize(PNG)
  assert.ok(dest.length < PNG.length)
})

test('pngQuantize honors posterization without throwing at default quality', async () => {
  await assert.doesNotReject(() => pngQuantize(PNG, { posterization: 4 }))
})

test('pngQuantize throws when min quality is unreachable', async () => {
  await assert.rejects(() => pngQuantize(PNG, { minQuality: 100, maxQuality: 100 }), {
    code: 'GenericFailure',
    message: /^Quantization quality \d+ below requested minimum 100$/,
  })
})

test('pngQuantize rejects out-of-range options', async () => {
  await assert.rejects(() => pngQuantize(PNG, { speed: 0 }), { code: 'InvalidArg', message: 'speed must be between 1 and 10, got 0' })
  await assert.rejects(() => pngQuantize(PNG, { speed: 11 }), { code: 'InvalidArg', message: 'speed must be between 1 and 10, got 11' })
  await assert.rejects(() => pngQuantize(PNG, { maxQuality: 101 }), { code: 'InvalidArg', message: 'maxQuality must be between 0 and 100, got 101' })
  await assert.rejects(() => pngQuantize(PNG, { minQuality: 200 }), { code: 'InvalidArg', message: 'minQuality must be between 0 and 100, got 200' })
  await assert.rejects(() => pngQuantize(PNG, { minQuality: 80, maxQuality: 50 }), {
    code: 'InvalidArg',
    message: 'minQuality (80) must not exceed maxQuality (50)',
  })
  await assert.rejects(() => pngQuantize(PNG, { colors: 0 }), { code: 'InvalidArg', message: 'colors must be between 1 and 256, got 0' })
  await assert.rejects(() => pngQuantize(PNG, { useZopfli: true }), {
    code: 'InvalidArg',
    message: 'useZopfli requires the `png_quantize_zopfli` cargo feature (enables oxipng/zopfli)',
  })
  // `colors` overrides the maxQuality ramp, so min > max is not a
  // validation error then; a failed quality gate is a GenericFailure.
  const err = await pngQuantize(PNG, { colors: 16, minQuality: 80, maxQuality: 50 }).then(
    () => null,
    (e) => e,
  )
  assert.notEqual(err?.code, 'InvalidArg')
})

test('pngQuantize honors an explicit colors contract even when the file grows', async () => {
  const px = new Uint8Array(4 * 4 * 4)
  for (let i = 0; i < 16; i++) {
    px[i * 4 + 0] = (i * 16) & 0xff
    px[i * 4 + 1] = (i * 37) & 0xff
    px[i * 4 + 2] = (i * 73) & 0xff
    px[i * 4 + 3] = 255
  }
  const tiny = Transformer.fromRgbaPixels(px, 4, 4).pngSync()
  const out = await pngQuantize(tiny, { colors: 1, minQuality: 0 })
  const tf = new Transformer(out)
  const { width, height } = tf.metadataSync()
  const raw = tf.rawPixelsSync()
  const ch = raw.length / (width * height)
  const distinct = new Set()
  for (let i = 0; i < raw.length; i += ch) {
    let key = 0
    for (let c = 0; c < ch; c++) key = (key * 257 + raw[i + c]) >>> 0
    distinct.add(key)
  }
  assert.equal(distinct.size, 1, 'output decodes to exactly one color')
})

test('pngQuantize rejects a non-PNG (JPEG) input', async () => {
  await assert.rejects(() => pngQuantize(JPEG), {
    code: 'InvalidArg',
    message: 'Decode png failed Format error decoding Png: Invalid PNG signature.',
  })
})

test('should be able to lossless optimize jpeg image', async () => {
  const dest = await compressJpeg(JPEG, { quality: 100 })
  assert.ok(dest.length < PNG.length)
})

test('should be able to lossy encode webp from png', () => {
  assert.ok(new Transformer(PNG).webpSync(90).length < PNG.length)
})

test('should be able to lossy encode webp from jpeg', () => {
  assert.ok(new Transformer(JPEG).webpSync(90).length < JPEG.length)
})

test('should be able to lossless encode webp from png', () => {
  assert.ok(new Transformer(PNG).webpLosslessSync().length < PNG.length)
})

test('should be able to lossless encode webp from jpeg', () => {
  assert.doesNotThrow(() => new Transformer(JPEG).webpLosslessSync())
})

test('should be able to encode avif from png', () => {
  assert.ok(new Transformer(PNG).avifSync({ speed: 10, threads: 1 }).length < PNG.length)
})

test('should be able to encode avif from jpeg', () => {
  assert.ok(new Transformer(JPEG).avifSync({ speed: 10, threads: 1 }).length < JPEG.length)
})
