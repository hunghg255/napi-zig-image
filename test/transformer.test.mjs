// A port of upstream's packages/binding/__test__/transformer.spec.mjs
// (AVA) to node:test. Tests of features this port does not have yet are
// kept as `todo`, with the reason.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { promises as fs } from 'node:fs'
import { join } from 'node:path'

import { decode } from 'blurhash'

import { BlendMode, Gravity, JsColorType, ResizeFit, Transformer } from '../index.mjs'
import { PNG, JPEG, WITH_EXIF_JPG, ORIENTATION_DIR, fixture } from './helpers.mjs'

test('should be able to get metadata from png', async () => {
  const decoder = new Transformer(PNG)
  const metadata = await decoder.metadata()
  assert.equal(metadata.width, 1024)
  assert.equal(metadata.height, 681)
})

test('should be able to get metadata from jpg', async () => {
  const decoder = new Transformer(JPEG)
  const metadata = await decoder.metadata()
  assert.equal(metadata.width, 1024)
  assert.equal(metadata.height, 678)
})

test('should be able to get exif from jpg', async () => {
  const decoder = new Transformer(WITH_EXIF_JPG)
  const metadata = await decoder.metadata(true)
  // Upstream's AVA snapshot (transformer.spec.mjs.md).
  assert.deepEqual(metadata, {
    colorType: 2,
    exif: {
      Orientation: 'Unknown (0112=5)',
      'Resolution Unit': 'in',
      'This image has an Exif SubIFD': '90',
      'X Resolution': '72 pixels per in',
      'Y Resolution': '72 pixels per in',
    },
    format: 'jpeg',
    height: 450,
    orientation: 5,
    width: 600,
  })
  assert.equal(metadata.orientation, 5)
  assert.equal(metadata.format, 'jpeg')
})

test('should be able to get metadata from jpg - sync', () => {
  const decoder = new Transformer(JPEG)
  const metadata = decoder.metadataSync()
  assert.equal(metadata.width, 1024)
  assert.equal(metadata.height, 678)
})

test('should be able to encode into webp', async () => {
  const decoder = new Transformer(PNG)
  await assert.doesNotReject(() => decoder.webp(75))
})

test('should be able to decode from avif', async () => {
  const decoder = new Transformer(PNG)
  const AVIF = await decoder.avif({ speed: 10, threads: 1 })
  const avifDecoder = new Transformer(AVIF)
  await assert.doesNotReject(() => avifDecoder.png())
})

test('should be able to decode from webp', async () => {
  const decoder = new Transformer(PNG)
  const WEBP = await decoder.webp()
  const webpDecoder = new Transformer(WEBP)
  await assert.doesNotReject(() => webpDecoder.png())
})

test('should be able to create transformer from raw rgba pixels', async () => {
  const pixels = decode('LEHV6nWB2yk8pyo0adR*.7kCMdnj', 32, 32)
  await assert.doesNotReject(() => Transformer.fromRgbaPixels(pixels, 32, 32).webp())
})

test('raw rgba pixels still report format "png" (#158)', () => {
  const pixels = decode('LEHV6nWB2yk8pyo0adR*.7kCMdnj', 32, 32)
  const meta = Transformer.fromRgbaPixels(pixels, 32, 32).metadataSync()
  assert.equal(meta.format, 'png')
})

test('should be able to create transformer from SVG', () => {
  assert.doesNotThrow(() => Transformer.fromSvg(fixture('input-debian.svg')).jpegSync())
})

const CANONICAL_WIDTH = 64
const CANONICAL_HEIGHT = 48

function classify(r, g, b) {
  const hi = (v) => v >= 160
  const lo = (v) => v <= 95
  if (hi(r) && lo(g) && lo(b)) return 'red'
  if (lo(r) && hi(g) && lo(b)) return 'green'
  if (lo(r) && lo(g) && hi(b)) return 'blue'
  if (hi(r) && hi(g) && hi(b)) return 'white'
  return `unknown(${r},${g},${b})`
}

function assertUpright(raw) {
  const bpp = raw.length / (CANONICAL_WIDTH * CANONICAL_HEIGHT)
  assert.equal(bpp, 3, 'output must be the upright canonical size (64x48 RGB)')
  const pixel = (x, y) => {
    const offset = (y * CANONICAL_WIDTH + x) * bpp
    return classify(raw[offset], raw[offset + 1], raw[offset + 2])
  }
  assert.equal(pixel(16, 12), 'red', 'top-left')
  assert.equal(pixel(48, 12), 'green', 'top-right')
  assert.equal(pixel(16, 36), 'blue', 'bottom-left')
  assert.equal(pixel(48, 36), 'white', 'bottom-right')
}

for (let orientation = 1; orientation <= 8; orientation++) {
  test(`rotate() honors exif orientation ${orientation} (#199)`, async () => {
    const buffer = await fs.readFile(join(ORIENTATION_DIR, `orientation_${orientation}.jpg`))
    const metadata = await new Transformer(buffer).metadata(true)
    assert.equal(metadata.orientation, orientation)
    assertUpright(await new Transformer(buffer).rotate().rawPixels())
  })
}

test('rotate() still applies exif orientation after metadata() (#199)', async () => {
  const buffer = await fs.readFile(join(ORIENTATION_DIR, 'orientation_6.jpg'))
  const transformer = new Transformer(buffer)
  await transformer.metadata()
  assertUpright(await transformer.rotate().rawPixels())
})

const roundTripMeta = async (buffer) => new Transformer(buffer).metadata()

test('metadata() reflects pending resize (async + sync, #158)', async () => {
  const expected = await roundTripMeta(await new Transformer(PNG).resize(256).png())
  const meta = await new Transformer(PNG).resize(256).metadata()
  assert.equal(meta.width, 256)
  assert.equal(meta.width, expected.width)
  assert.equal(meta.height, expected.height)
  const metaSync = new Transformer(PNG).resize(256).metadataSync()
  assert.equal(metaSync.width, 256)
  assert.equal(metaSync.width, expected.width)
  assert.equal(metaSync.height, expected.height)
})

test('metadata() reflects resize Cover (exact dims, #158)', async () => {
  const meta = await new Transformer(PNG).resize({ width: 200, height: 100, fit: ResizeFit.Cover }).metadata()
  assert.equal(meta.width, 200)
  assert.equal(meta.height, 100)
})

test('metadata() reflects resize Inside (aspect-clamped, #158)', async () => {
  const expected = await roundTripMeta(
    await new Transformer(PNG).resize({ width: 200, height: 100, fit: ResizeFit.Inside }).png(),
  )
  const meta = await new Transformer(PNG).resize({ width: 200, height: 100, fit: ResizeFit.Inside }).metadata()
  assert.notEqual(meta.width, 200)
  assert.equal(meta.width, expected.width)
  assert.equal(meta.height, expected.height)
})

test('metadata() reflects crop (#158)', async () => {
  const meta = await new Transformer(PNG).crop(0, 0, 100, 50).metadata()
  assert.equal(meta.width, 100)
  assert.equal(meta.height, 50)
})

test('metadata() reflects out-of-bounds crop, clamped (#158)', async () => {
  const expected = await roundTripMeta(await new Transformer(PNG).crop(1000, 600, 500, 500).png())
  const meta = await new Transformer(PNG).crop(1000, 600, 500, 500).metadata()
  assert.equal(meta.width, expected.width)
  assert.equal(meta.height, expected.height)
})

test('metadata() reflects rotate() exif orientation swap (#158)', async () => {
  const buffer = await fs.readFile(join(ORIENTATION_DIR, 'orientation_6.jpg'))
  const expected = await roundTripMeta(await new Transformer(buffer).rotate().png())
  const meta = await new Transformer(buffer).rotate().metadata(true)
  assert.equal(meta.width, expected.width)
  assert.equal(meta.height, expected.height)
  assert.equal(meta.orientation, undefined)
  assert.equal(expected.orientation, undefined, 'encoded round-trip carries no orientation')
})

test('metadata(true) drops Orientation EXIF key after rotate(), keeps other tags (#158)', async () => {
  const source = await new Transformer(WITH_EXIF_JPG).metadata(true)
  assert.ok('Orientation' in source.exif, 'source has an Orientation EXIF key')
  const otherKeys = Object.keys(source.exif).filter((k) => k !== 'Orientation')
  assert.ok(otherKeys.length > 0, 'source has at least one non-Orientation EXIF key')

  const meta = await new Transformer(WITH_EXIF_JPG).rotate().metadata(true)
  assert.equal(meta.orientation, undefined)
  assert.ok(meta.exif)
  assert.equal('Orientation' in meta.exif, false, 'stale Orientation EXIF key dropped')
  for (const k of otherKeys) {
    assert.equal(meta.exif[k], source.exif[k], `retained source EXIF tag ${k}`)
  }
  const roundTrip = await roundTripMeta(await new Transformer(WITH_EXIF_JPG).rotate().png())
  assert.equal(roundTrip.orientation, undefined, 'encoded output has no orientation')
})

test('metadata() reflects grayscale colorType (#158)', async () => {
  const expected = await roundTripMeta(await new Transformer(PNG).grayscale().png())
  const meta = await new Transformer(PNG).grayscale().metadata()
  assert.equal(meta.colorType, expected.colorType)
  assert.notEqual(meta.colorType, JsColorType.Rgb8)
})

test('metadata() reflects fastResize dims + Rgba8 colorType (#158)', async () => {
  const expected = await roundTripMeta(await new Transformer(PNG).fastResize({ width: 256 }).png())
  const meta = await new Transformer(PNG).fastResize({ width: 256 }).metadata()
  assert.equal(meta.width, 256)
  assert.equal(meta.width, expected.width)
  assert.equal(meta.height, expected.height)
  assert.equal(meta.colorType, JsColorType.Rgba8)
})

test('metadata() reflects chained rotate().resize().crop() in order (#158)', async () => {
  const buffer = await fs.readFile(join(ORIENTATION_DIR, 'orientation_6.jpg'))
  const expected = await roundTripMeta(await new Transformer(buffer).rotate().resize(300).crop(10, 10, 100, 80).png())
  const meta = await new Transformer(buffer).rotate().resize(300).crop(10, 10, 100, 80).metadata(true)
  assert.equal(meta.width, expected.width)
  assert.equal(meta.height, expected.height)
})

test('metadata() does not mutate cache; encode applies transform once (#158)', async () => {
  const transformer = new Transformer(PNG)
  transformer.resize(256)
  const meta = await transformer.metadata()
  assert.equal(meta.width, 256)
  const encoded = await transformer.png()
  const after = await roundTripMeta(encoded)
  assert.equal(after.width, 256, 'resize applied exactly once, not re-resized')
})

test('metadata() (withExif=false) suppresses EXIF/orientation when rotate pending (#158, F1)', async () => {
  const buffer = await fs.readFile(join(ORIENTATION_DIR, 'orientation_6.jpg'))
  const withExif = await new Transformer(buffer).rotate().metadata(true)
  const meta = await new Transformer(buffer).rotate().metadata()
  assert.equal(meta.width, withExif.width)
  assert.equal(meta.height, withExif.height)
  assert.notEqual(meta.width, meta.height, 'dimensions are swapped (portrait -> landscape)')
  assert.equal(meta.exif, undefined)
  assert.equal(meta.orientation, undefined)
})

test('metadata() (withExif=false) suppresses rich EXIF on with-exif.jpg when rotate pending (#158, F1)', async () => {
  const meta = await new Transformer(WITH_EXIF_JPG).rotate().metadata()
  assert.equal(meta.exif, undefined)
  assert.equal(meta.orientation, undefined)
  const withExif = await new Transformer(WITH_EXIF_JPG).rotate().metadata(true)
  assert.equal(meta.width, withExif.width)
  assert.equal(meta.height, withExif.height)
})

test('metadata(true) still returns EXIF + orientation on with-exif.jpg (#158, F1 guard)', async () => {
  const meta = await new Transformer(WITH_EXIF_JPG).metadata(true)
  assert.equal(meta.orientation, 5)
  assert.ok(meta.exif)
  assert.ok(Object.keys(meta.exif).length > 0)
})

test('rawPixelsSync() reflects resize, matching async rawPixels() (#158, F2)', async () => {
  const sm = new Transformer(PNG).resize(256).metadataSync()
  const expected = sm.width * sm.height * 4
  const syncLen = new Transformer(PNG).resize(256).rawPixelsSync().length
  const asyncLen = (await new Transformer(PNG).resize(256).rawPixels()).length
  assert.equal(syncLen, asyncLen, 'sync raw pixels match async raw pixels')
  assert.equal(syncLen, expected, 'sync raw pixels length == width*height*channels of resized dims')
})

test('rawPixelsSync() reflects crop (#158, F2)', async () => {
  const sm = new Transformer(PNG).crop(0, 0, 100, 50).metadataSync()
  const expected = sm.width * sm.height * 4
  const syncLen = new Transformer(PNG).crop(0, 0, 100, 50).rawPixelsSync().length
  const asyncLen = (await new Transformer(PNG).crop(0, 0, 100, 50).rawPixels()).length
  assert.equal(syncLen, asyncLen)
  assert.equal(syncLen, expected)
})

test('rawPixelsSync() with no transform == decoded width*height*channels (#158, F2)', () => {
  const sm = new Transformer(PNG).metadataSync()
  assert.equal(new Transformer(PNG).rawPixelsSync().length, sm.width * sm.height * 4)
})

test('reuse: crop metadata is stable across an encode (no cache mutation, #158)', () => {
  const transformer = new Transformer(PNG).crop(10, 10, 100, 80)
  const before = transformer.metadataSync()
  assert.equal(before.width, 100)
  assert.equal(before.height, 80)
  transformer.pngSync()
  const after = transformer.metadataSync()
  assert.equal(after.width, 100, 'crop applied once, not re-cropped by the prior encode')
  assert.equal(after.height, 80)
  assert.equal(transformer.rawPixelsSync().length, 100 * 80 * 4)
  assert.equal(transformer.rawPixelsSync().length, 100 * 80 * 4)
})

test('reuse: two encodes on one instance produce identical dims (#158)', () => {
  const transformer = new Transformer(PNG).crop(10, 10, 100, 80)
  const d1 = new Transformer(transformer.pngSync()).metadataSync()
  const d2 = new Transformer(transformer.pngSync()).metadataSync()
  assert.equal(d1.width, 100)
  assert.equal(d1.height, 80)
  assert.equal(d2.width, d1.width, 'second encode is not double-cropped')
  assert.equal(d2.height, d1.height)
})

test('reuse: no-transform encode borrows cache, two encodes are byte-identical (#158)', () => {
  const transformer = new Transformer(PNG)
  const first = transformer.pngSync()
  const second = transformer.pngSync()
  assert.ok(Buffer.from(first).equals(Buffer.from(second)), 'borrow path leaves the cached decode untouched')
})

test('opacity(factor) multiplies the alpha channel (#42)', async () => {
  const opaque = Uint8Array.from([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255])
  const raw = await Transformer.fromRgbaPixels(opaque, 2, 2).opacity(0.5).rawPixels()
  assert.deepEqual([raw[3], raw[7], raw[11], raw[15]], [128, 128, 128, 128])
  assert.equal(raw[0], 255)
  assert.equal(raw[1], 0)
  assert.equal(raw[2], 0)
})

test('opacity(0) is fully transparent, opacity(1) leaves alpha unchanged (#42)', async () => {
  const opaque = Uint8Array.from([10, 20, 30, 255])
  const zero = await Transformer.fromRgbaPixels(opaque, 1, 1).opacity(0).rawPixels()
  assert.equal(zero[3], 0)
  const one = await Transformer.fromRgbaPixels(opaque, 1, 1).opacity(1).rawPixels()
  assert.equal(one[3], 255)
})

test('opacity clamps factor above 1 (#42)', async () => {
  const opaque = Uint8Array.from([10, 20, 30, 200])
  const raw = await Transformer.fromRgbaPixels(opaque, 1, 1).opacity(2).rawPixels()
  assert.equal(raw[3], 200)
})

test('opacity scales existing partial alpha (#42)', async () => {
  const semi = Uint8Array.from([10, 20, 30, 100])
  const raw = await Transformer.fromRgbaPixels(semi, 1, 1).opacity(0.5).rawPixels()
  assert.equal(raw[3], 50)
})

test('opacity converts an RGB source to RGBA in metadata (#42)', async () => {
  const meta = await new Transformer(JPEG).opacity(0.5).metadata()
  assert.equal(meta.colorType, JsColorType.Rgba8)
})

test('opacity scales the source alpha regardless of a staged contrast filter (#42)', async () => {
  const opaque = Uint8Array.from([100, 120, 140, 255])
  const hi = await Transformer.fromRgbaPixels(opaque, 1, 1).opacity(0.25).adjustContrast(100).rawPixels()
  assert.equal(hi[3], 64, 'round(255 * 0.25) survives positive contrast')
  assert.notEqual(hi[0], 100, 'contrast still affects the RGB channels')
  const lo = await Transformer.fromRgbaPixels(opaque, 1, 1).opacity(0.5).adjustContrast(-50).rawPixels()
  assert.equal(lo[3], 128, 'round(255 * 0.5) survives negative contrast')
})

const EDGE = () => Uint8Array.from([10, 10, 10, 0, 10, 10, 10, 0, 10, 10, 10, 255, 10, 10, 10, 255])

test('opacity keeps a spatial filter (blur) alpha feathering (#42)', async () => {
  const raw = await Transformer.fromRgbaPixels(EDGE(), 4, 1).blur(1.2).opacity(0.5).rawPixels()
  const alpha = [raw[3], raw[7], raw[11], raw[15]]
  assert.ok(alpha[1] > 0, 'blur feathering reaches the transparent side (not a hard 0)')
  assert.ok(alpha[2] < 128, 'blur feathering softens the opaque side (not a hard 128)')
  assert.ok(alpha[0] <= alpha[1] && alpha[1] <= alpha[2] && alpha[2] <= alpha[3], 'monotonic gradient')
})

test('opacity keeps blur feathering even when adjustContrast is also staged (#42)', async () => {
  const raw = await Transformer.fromRgbaPixels(EDGE(), 4, 1).adjustContrast(100).blur(1.2).opacity(0.5).rawPixels()
  const alpha = [raw[3], raw[7], raw[11], raw[15]]
  assert.ok(alpha[1] > 0, 'blur feathering reaches the transparent side despite contrast')
  assert.ok(alpha[2] < 128, 'blur feathering softens the opaque side despite contrast')
  assert.ok(alpha[0] <= alpha[1] && alpha[1] <= alpha[2] && alpha[2] <= alpha[3], 'monotonic gradient despite contrast')
})

test('opacity on a grayscale (LumaA) source preserves alpha through contrast (#42)', async () => {
  const gray = Uint8Array.from([120, 120, 120, 200])
  const raw = await Transformer.fromRgbaPixels(gray, 1, 1).grayscale().adjustContrast(80).opacity(0.5).rawPixels()
  assert.equal(raw[3], 100, 'contrast must not change the alpha opacity scales on the LumaA path')
})

test('huerotate leaves a grayscale (LumaA) luma unchanged (#42)', async () => {
  const gray = Uint8Array.from([120, 120, 120, 255])
  const raw = await Transformer.fromRgbaPixels(gray, 1, 1).grayscale().huerotate(90).opacity(1).rawPixels()
  assert.ok(Math.abs(raw[0] - 120) <= 1, `grayscale R preserved through huerotate; got ${raw[0]}`)
  assert.ok(Math.abs(raw[2] - 120) <= 1, `grayscale B preserved through huerotate; got ${raw[2]}`)
  assert.equal(raw[3], 255, 'alpha preserved')
})

test('opacity on the overlay source blends, keeping the bottom visible (#42)', async () => {
  const blueOpaque = Uint8Array.from([0, 0, 255, 255])
  const redOpaque = Uint8Array.from([255, 0, 0, 255])
  const fadedTop = await Transformer.fromRgbaPixels(redOpaque, 1, 1).opacity(0.5).png()
  const raw = await Transformer.fromRgbaPixels(blueOpaque, 1, 1).overlay(fadedTop, 0, 0).rawPixels()
  assert.ok(raw[0] > 100, 'top red contributes')
  assert.ok(raw[2] > 100, 'bottom blue is not hidden')
  assert.ok(raw[3] >= 254, 'composite over an opaque bottom stays opaque')
})

test('reuse: rotate metadata is stable across raw pixels + encode (#158)', async () => {
  const buffer = await fs.readFile(join(ORIENTATION_DIR, 'orientation_6.jpg'))
  const transformer = new Transformer(buffer).rotate()
  const upright = new Transformer(transformer.pngSync()).metadataSync()
  assert.equal(upright.width, CANONICAL_WIDTH)
  assert.equal(upright.height, CANONICAL_HEIGHT)
  const before = transformer.metadataSync()
  assert.equal(before.width, upright.width)
  assert.equal(before.height, upright.height)
  transformer.rawPixelsSync()
  const after = transformer.metadataSync()
  assert.equal(after.width, upright.width, 'rotate applied once, not re-rotated by the prior encode')
  assert.equal(after.height, upright.height)
})

const fill = (n, c) => Uint8Array.from(Array.from({ length: n * n }, () => c).flat())

test('composite Multiply halves two mid-grays (#138)', async () => {
  const gray = Uint8Array.from([128, 128, 128, 255])
  const topPng = await Transformer.fromRgbaPixels(gray, 1, 1).png()
  const raw = await Transformer.fromRgbaPixels(gray, 1, 1).composite(topPng, { blend: BlendMode.Multiply }).rawPixels()
  assert.ok(raw[0] >= 63 && raw[0] <= 65, `Multiply of two mid-grays ~= 64; got ${raw[0]}`)
  assert.equal(raw[3], 255, 'opaque base stays opaque')
})

test('composite Gravity.SouthEast places the overlay bottom-right (#138)', async () => {
  const topPng = await Transformer.fromRgbaPixels(fill(2, [10, 20, 30, 255]), 2, 2).png()
  const raw = await Transformer.fromRgbaPixels(fill(4, [0, 0, 0, 255]), 4, 4)
    .composite(topPng, { gravity: Gravity.SouthEast })
    .rawPixels()
  assert.deepEqual(Array.from(raw.slice(60, 64)), [10, 20, 30, 255])
  assert.deepEqual(Array.from(raw.slice(0, 4)), [0, 0, 0, 255])
})

test('composite clearing modes clear pixels outside a sub-base overlay (sharp parity #138)', async () => {
  const W = 4
  const H = 4
  const base = new Uint8Array(W * H * 4)
  for (let i = 0; i < W * H; i++) base.set([20 + i * 10, 200 - i * 8, 50 + i * 5, 255], i * 4)
  const overlay = await Transformer.fromRgbaPixels(Uint8Array.from([255, 255, 255, 255]), 1, 1).png()
  const raw = await Transformer.fromRgbaPixels(base.slice(), W, H)
    .composite(overlay, { left: 0, top: 0, blend: BlendMode.DestIn })
    .rawPixels()
  const at = (x, y) => Array.from(raw.slice((y * W + x) * 4, (y * W + x) * 4 + 4))
  assert.deepEqual(at(0, 0), [20, 200, 50, 255], 'covered pixel keeps the destination (DestIn)')
  assert.deepEqual(at(3, 3), [0, 0, 0, 0], 'uncovered pixel is cleared to transparent (matches sharp)')
})

test('composite tile covers the whole base (#138)', async () => {
  const topPng = await Transformer.fromRgbaPixels(fill(2, [10, 20, 30, 255]), 2, 2).png()
  const raw = await Transformer.fromRgbaPixels(fill(4, [50, 60, 70, 255]), 4, 4).composite(topPng, { tile: true }).rawPixels()
  for (let i = 0; i < 16; i++) {
    assert.deepEqual(Array.from(raw.slice(i * 4, i * 4 + 4)), [10, 20, 30, 255], `pixel ${i}`)
  }
})

test('composite DestOver keeps the opaque backdrop (#138)', async () => {
  const topPng = await Transformer.fromRgbaPixels(Uint8Array.from([0, 0, 255, 255]), 1, 1).png()
  const raw = await Transformer.fromRgbaPixels(Uint8Array.from([255, 0, 0, 255]), 1, 1)
    .composite(topPng, { blend: BlendMode.DestOver })
    .rawPixels()
  assert.deepEqual(Array.from(raw), [255, 0, 0, 255])
})

test('composite chains preserve intermediate alpha on an opaque base (#138)', async () => {
  const red = await Transformer.fromRgbaPixels(fill(40, [255, 0, 0, 255]), 40, 40).png()
  const green = await Transformer.fromRgbaPixels(fill(40, [0, 255, 0, 255]), 40, 40).png()
  const raw = await new Transformer(JPEG)
    .composite(red, { left: 0, top: 0, blend: BlendMode.DestOut })
    .composite(green, { left: 0, top: 0, blend: BlendMode.DestOver })
    .rawPixels()
  assert.ok(raw[1] > 200 && raw[0] < 60 && raw[2] < 60, `expected green at (0,0), got [${raw[0]},${raw[1]},${raw[2]}]`)
})

test('composite Dest preserves destination color stored under alpha 0 (#138)', async () => {
  const n = 8
  const top = await Transformer.fromRgbaPixels(fill(n, [255, 255, 255, 255]), n, n).png()
  const raw = await Transformer.fromRgbaPixels(fill(n, [200, 100, 50, 0]), n, n)
    .composite(top, { left: 0, top: 0, blend: BlendMode.Dest })
    .rawPixels()
  assert.deepEqual(Array.from(raw.slice(0, 4)), [200, 100, 50, 0])
})

test('composite alpha persists across an interleaved legacy overlay() on a no-alpha base (#138)', async () => {
  const opaque = await Transformer.fromRgbaPixels(fill(40, [10, 20, 30, 255]), 40, 40).png()
  const red50 = await Transformer.fromRgbaPixels(fill(40, [255, 0, 0, 128]), 40, 40).png()
  const green = await Transformer.fromRgbaPixels(fill(40, [0, 255, 0, 255]), 40, 40).png()
  const raw = await new Transformer(JPEG)
    .composite(opaque, { left: 0, top: 0, blend: BlendMode.DestOut })
    .overlay(red50, 0, 0)
    .composite(green, { left: 0, top: 0, blend: BlendMode.DestOver })
    .rawPixels()
  assert.ok(raw[1] > 100, `expected green to persist through the chain, got [${raw[0]},${raw[1]},${raw[2]}]`)
  assert.ok(raw[2] < 30, `blue should be ~0, got [${raw[0]},${raw[1]},${raw[2]}]`)
})

test('composite opacity fades the overlay (#138)', async () => {
  const topPng = await Transformer.fromRgbaPixels(Uint8Array.from([255, 0, 0, 255]), 1, 1).png()
  const raw = await Transformer.fromRgbaPixels(Uint8Array.from([0, 0, 255, 255]), 1, 1)
    .composite(topPng, { opacity: 0.5 })
    .rawPixels()
  assert.ok(raw[0] >= 127 && raw[0] <= 129, `faded red ~= 128; got ${raw[0]}`)
  assert.ok(raw[2] >= 127 && raw[2] <= 129, `remaining blue ~= 128; got ${raw[2]}`)
  assert.equal(raw[3], 255, 'opaque base stays opaque')
})

test('composite default placement is the centre of the base (#138)', async () => {
  const topPng = await Transformer.fromRgbaPixels(fill(2, [10, 20, 30, 255]), 2, 2).png()
  const raw = await Transformer.fromRgbaPixels(fill(4, [0, 0, 0, 255]), 4, 4).composite(topPng).rawPixels()
  assert.deepEqual(Array.from(raw.slice(40, 44)), [10, 20, 30, 255])
  assert.deepEqual(Array.from(raw.slice(0, 4)), [0, 0, 0, 255])
})

test('composite throws when only one of left/top is set (#138)', async () => {
  const topPng = await Transformer.fromRgbaPixels(Uint8Array.from([10, 20, 30, 255]), 1, 1).png()
  const base = Uint8Array.from([0, 0, 0, 255])
  assert.throws(() => Transformer.fromRgbaPixels(base, 1, 1).composite(topPng, { left: 1 }))
  assert.throws(() => Transformer.fromRgbaPixels(base, 1, 1).composite(topPng, { top: 1 }))
})

test('composite sanitizes NaN opacity to a full overlay (#138)', async () => {
  const topPng = await Transformer.fromRgbaPixels(Uint8Array.from([255, 0, 0, 255]), 1, 1).png()
  const raw = await Transformer.fromRgbaPixels(Uint8Array.from([0, 0, 255, 255]), 1, 1)
    .composite(topPng, { opacity: NaN })
    .rawPixels()
  assert.ok(raw[0] >= 254, `NaN opacity -> full red overlay; got ${raw[0]}`)
  assert.ok(raw[2] <= 1, `blue fully covered; got ${raw[2]}`)
  assert.equal(raw[3], 255, 'opaque base stays opaque')
})

test('composite rejects an oversized overlay while overlay() clips (#138)', async () => {
  const topPng = await Transformer.fromRgbaPixels(fill(4, [10, 20, 30, 255]), 4, 4).png()
  await assert.rejects(
    () => Transformer.fromRgbaPixels(fill(2, [0, 0, 0, 255]), 2, 2).composite(topPng).png(),
    /same dimensions or smaller/,
  )
  await assert.doesNotReject(() => Transformer.fromRgbaPixels(fill(2, [0, 0, 0, 255]), 2, 2).overlay(topPng, 0, 0).png())
})
