// The WebP parts of upstream's optimize.spec.mjs; the rest (oxipng,
// libimagequant, mozjpeg recompression, AVIF) is not ported yet.
import { test } from 'node:test'
import assert from 'node:assert/strict'

import { Transformer } from '../index.mjs'
import { PNG, JPEG } from './helpers.mjs'

const todo = (name, why) => test(name, { todo: why })

todo('should be able to lossy optimize png image which has gama chunk', 'pngQuantize (libimagequant) is not ported yet')
todo('should be able to lossless optimize png image', 'losslessCompressPng (oxipng) is not ported yet')
todo('should be able to lossy optimize png image', 'pngQuantize (libimagequant) is not ported yet')
todo('pngQuantize roundtrip preserves dimensions and shrinks file', 'pngQuantize is not ported yet')
todo('pngQuantize shrinks the file at both low and high quality', 'pngQuantize is not ported yet')
todo('pngQuantize with default options does not throw on a real photo', 'pngQuantize is not ported yet')
todo('pngQuantize honors posterization without throwing at default quality', 'pngQuantize is not ported yet')
todo('pngQuantize throws when min quality is unreachable', 'pngQuantize is not ported yet')
todo('pngQuantize rejects out-of-range options', 'pngQuantize is not ported yet')
todo('pngQuantize honors an explicit colors contract even when the file grows', 'pngQuantize is not ported yet')
todo('pngQuantize rejects a non-PNG (JPEG) input', 'pngQuantize is not ported yet')
todo('should be able to lossless optimize jpeg image', 'compressJpeg is not ported yet')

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
