// Port of upstream's __test__/heic.spec.mjs (ava -> node:test), with the
// same fixtures (test/fixtures/*.heic, upstream's repo root files) and the
// same platform gating. HEIC goes through the OS codec (ImageIO on macOS,
// WIC on Windows), so on Linux only the rejection tests run here; the macOS
// and Windows tests run in CI on those runners.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import os from 'node:os'

import * as upstream from '@napi-rs/image'
import { JsColorType, Transformer, __napiBindingTarget } from '../index.mjs'
import { fixture, PNG } from './helpers.mjs'

// 8-bit fixture: `sips -s format heic un-optimized.png --out un-optimized.heic` (1024x681).
const HEIC = fixture('un-optimized.heic')
// Genuine 10-bit fixture (HEVC Main10), generated via ImageIO from a 16-bit Display-P3 source.
const HEIC_10BIT = fixture('un-optimized-10bit.heic')
// `heif-enc --rotate-cw 90 un-optimized.png`: a HEIF `irot` (90deg CW), no EXIF orientation.
const HEIC_ROT90 = fixture('rot90-irot.heic')

// ava's assertions, on node:assert.
const t = {
  is: (a, b, m) => assert.equal(a, b, m),
  not: (a, b, m) => assert.notEqual(a, b, m),
  true: (v, m) => assert.ok(v, m),
  throws: (f, expected, m) => assert.throws(f, (e) => (expected?.message && assert.match(e.message, expected.message, m), true), m),
  throwsAsync: (f, expected, m) =>
    assert.rejects(f, (e) => (expected?.message && assert.match(e.message, expected.message, m), true), m),
}

const hasHeic = typeof Transformer.prototype.heicSync === 'function'
// The WebAssembly build has no OS codec on any host (as upstream's).
const isWasm = __napiBindingTarget !== 'native'
const isMac = !isWasm && os.platform() === 'darwin'
const isWindows = !isWasm && os.platform() === 'win32'

// Does this host have the OS HEIC codec? macOS always does; Windows needs
// the Store HEVC/HEIF extensions (absent on Server / CI runners).
const codecInstalled = await (async () => {
  if (isMac) return true
  if (!isWindows || !hasHeic) return false
  try {
    await new Transformer(HEIC).metadata()
    return true
  } catch {
    return false
  }
})()

// Upstream skips the codec tests for the x64 macOS binding under Rosetta
// (ImageIO HEIC work there is slow and can hang).
const isX64Mac = isMac && os.arch() === 'x64'

const skip = (name, fn) => test(name, { skip: true }, fn)
const onMacApi = isMac ? test : skip
const onMac = isMac && !isX64Mac ? test : skip
const onWinCodec = isWindows && codecInstalled ? test : skip
const onCodec = codecInstalled && !isX64Mac ? test : skip
const onWinNoCodec = isWindows && hasHeic && !codecInstalled ? test : skip
const offHeic = !isMac && !isWindows && hasHeic ? test : skip
const onWindows = isWindows ? test : skip

onMacApi('native macOS exposes the HEIC API surface', () => {
  t.is(typeof Transformer.prototype.heic, 'function')
  t.is(typeof Transformer.prototype.heicSync, 'function')
})

onWindows('native Windows exposes the HEIC API surface', () => {
  t.is(typeof Transformer.prototype.heic, 'function')
  t.is(typeof Transformer.prototype.heicSync, 'function')
})

onMac('decodes heic metadata', async () => {
  const metadata = await new Transformer(HEIC).metadata()
  t.is(metadata.format, 'heic')
  t.is(metadata.width, 1024)
  t.is(metadata.height, 681)
  t.is(metadata.colorType, JsColorType.Rgba8)
})

onMac('heic metadata(false) preserves decoder orientation (#158, F1)', async () => {
  const metadata = await new Transformer(HEIC).metadata()
  t.not(metadata.orientation, undefined)
  t.not(metadata.orientation, null)
})

onMac('decodes heic to png/jpeg/webp', async () => {
  const png = await new Transformer(HEIC).png()
  t.true(Buffer.isBuffer(png))
  t.true(png.length > 0)
  const jpeg = await new Transformer(HEIC).jpeg(80)
  t.true(Buffer.isBuffer(jpeg))
  t.true(jpeg.length > 0)
  const webp = await new Transformer(HEIC).webp(80)
  t.true(Buffer.isBuffer(webp))
  t.true(webp.length > 0)
})

onMac('10-bit heic decodes to rgba16', async () => {
  const metadata = await new Transformer(HEIC_10BIT).metadata()
  t.is(metadata.format, 'heic')
  t.is(metadata.width, 256)
  t.is(metadata.height, 256)
  t.is(metadata.colorType, JsColorType.Rgba16)
})

onMac('10-bit heic re-encodes to png', async () => {
  const png = await new Transformer(HEIC_10BIT).png()
  t.true(Buffer.isBuffer(png))
  t.true(png.length > 0)
})

onCodec('decode preserves orientation (not vertically flipped)', () => {
  const heicRaw = new Transformer(HEIC).rawPixelsSync()
  const pngRaw = new Transformer(PNG).rawPixelsSync()
  const W = 1024
  const H = 681
  t.is(heicRaw.length, W * H * 4)
  t.is(pngRaw.length, W * H * 4)
  const meanAbsDiff = (flip) => {
    let sum = 0
    for (let y = 0; y < H; y++) {
      const srcY = flip ? H - 1 - y : y
      for (let x = 0; x < W; x++) {
        const h = (y * W + x) * 4
        const p = (srcY * W + x) * 4
        sum += Math.abs(heicRaw[h] - pngRaw[p])
        sum += Math.abs(heicRaw[h + 1] - pngRaw[p + 1])
        sum += Math.abs(heicRaw[h + 2] - pngRaw[p + 2])
      }
    }
    return sum / (W * H * 3)
  }
  const upright = meanAbsDiff(false)
  const flipped = meanAbsDiff(true)
  t.true(upright < flipped, `decode looks vertically flipped (upright=${upright}, flipped=${flipped})`)
  t.true(upright < 10, `decode differs too much from its source image (upright=${upright})`)
})

onMac('heic irot orientation surfaces as a tag (macOS, pixels un-baked)', async () => {
  const m = await new Transformer(HEIC_ROT90).metadata()
  t.is(m.format, 'heic')
  t.is(m.width, 1024)
  t.is(m.height, 681)
  t.is(m.orientation, 6)
})

onMac('heic irot orientation is applied by rotate() (macOS)', async () => {
  // Not in upstream's spec: the stored orientation drives `.rotate()`.
  const m = await new Transformer(HEIC_ROT90).rotate().metadata()
  t.is(m.width, 681)
  t.is(m.height, 1024)
  t.is(m.orientation ?? null, null)
})

onWinCodec('heic irot orientation is baked by WIC (Windows, upright dims)', async () => {
  const m = await new Transformer(HEIC_ROT90).metadata()
  t.is(m.format, 'heic')
  t.is(m.width, 681)
  t.is(m.height, 1024)
  t.is(m.orientation ?? null, null)
})

onWinNoCodec('heic decode rejected without the OS codec', async () => {
  await t.throwsAsync(() => new Transformer(HEIC).metadata(), { message: /codec.*not installed/i })
})

offHeic('heic decode rejected off macOS/Windows', async () => {
  await t.throwsAsync(() => new Transformer(HEIC).metadata(), {
    message: /only supported on macOS and Windows/,
  })
})

// --- encode ---

onCodec('encodes png -> heic (round-trip)', async () => {
  const buf = await new Transformer(PNG).heic()
  t.true(Buffer.isBuffer(buf))
  t.true(buf.length > 0)
  const meta = await new Transformer(Buffer.from(buf)).metadata()
  t.is(meta.format, 'heic')
  t.is(meta.width, 1024)
  t.is(meta.height, 681)
})

onCodec('heic encode preserves channel order (no R/B swap)', async () => {
  const WIDTH = 32
  const HEIGHT = 32
  const pixels = Buffer.alloc(WIDTH * HEIGHT * 4)
  for (let i = 0; i < WIDTH * HEIGHT; i++) {
    pixels[i * 4] = 210
    pixels[i * 4 + 1] = 90
    pixels[i * 4 + 2] = 40
    pixels[i * 4 + 3] = 255
  }
  const buf = Transformer.fromRgbaPixels(pixels, WIDTH, HEIGHT).heicSync()
  const raw = new Transformer(Buffer.from(buf)).rawPixelsSync()
  const c = (Math.floor(HEIGHT / 2) * WIDTH + Math.floor(WIDTH / 2)) * 4
  const [r, g, b] = [raw[c], raw[c + 1], raw[c + 2]]
  t.true(r > g && g > b, `channel order not preserved (got r=${r} g=${g} b=${b}, expected r>g>b)`)
  t.true(r > 150, `red should stay dominant, got ${r}`)
  t.true(b < 110, `blue should stay the minimum, got ${b}`)
})

onCodec('heic max quality (quality 100)', async () => {
  const buf = new Transformer(PNG).heicSync({ quality: 100 })
  t.true(Buffer.isBuffer(buf))
  t.true(buf.length > 0)
  const meta = await new Transformer(Buffer.from(buf)).metadata()
  t.is(meta.format, 'heic')
  t.is(meta.width, 1024)
  t.is(meta.height, 681)
})

onMac('heic 10-bit round-trip', async () => {
  const buf = new Transformer(HEIC_10BIT).heicSync({ bitDepth: 10 })
  t.true(Buffer.isBuffer(buf))
  t.true(buf.length > 0)
  const meta = await new Transformer(Buffer.from(buf)).metadata()
  t.is(meta.format, 'heic')
  t.is(meta.colorType, JsColorType.Rgba16)
})

const alphaRamp = (WIDTH, HEIGHT) => {
  const pixels = Buffer.alloc(WIDTH * HEIGHT * 4)
  for (let y = 0; y < HEIGHT; y++) {
    for (let x = 0; x < WIDTH; x++) {
      const i = (y * WIDTH + x) * 4
      pixels[i] = 200
      pixels[i + 1] = 100
      pixels[i + 2] = 50
      pixels[i + 3] = Math.round((x / (WIDTH - 1)) * 255)
    }
  }
  return pixels
}

onMac('encodes transparent rgba -> heic (alpha round-trip)', async () => {
  const WIDTH = 32
  const HEIGHT = 32
  const pixels = alphaRamp(WIDTH, HEIGHT)
  const syncBuf = Transformer.fromRgbaPixels(pixels, WIDTH, HEIGHT).heicSync()
  t.true(Buffer.isBuffer(syncBuf))
  t.true(syncBuf.length > 0)
  const asyncBuf = await Transformer.fromRgbaPixels(pixels, WIDTH, HEIGHT).heic({ quality: 90 })
  t.true(Buffer.isBuffer(asyncBuf))
  t.true(asyncBuf.length > 0)
  const meta = await new Transformer(Buffer.from(syncBuf)).metadata()
  t.is(meta.format, 'heic')
  t.is(meta.width, WIDTH)
  t.is(meta.height, HEIGHT)
  t.is(meta.colorType, JsColorType.Rgba8)
  const raw = new Transformer(Buffer.from(syncBuf)).rawPixelsSync()
  t.is(raw.length, WIDTH * HEIGHT * 4)
  const midRow = Math.floor(HEIGHT / 2)
  const leftAlpha = raw[(midRow * WIDTH + 0) * 4 + 3]
  const rightAlpha = raw[(midRow * WIDTH + (WIDTH - 1)) * 4 + 3]
  t.true(leftAlpha < 128, `left-edge alpha should be transparent, got ${leftAlpha}`)
  t.true(rightAlpha > 200, `right-edge alpha should be opaque, got ${rightAlpha}`)
  t.true(rightAlpha > leftAlpha, `alpha gradient direction lost (left=${leftAlpha}, right=${rightAlpha})`)
})

onWinCodec('heic rejects bitDepth:10 on Windows', async () => {
  await t.throwsAsync(() => new Transformer(HEIC_10BIT).heic({ bitDepth: 10 }), {
    message: /10-bit.*not supported on Windows/,
  })
  t.throws(() => new Transformer(HEIC_10BIT).heicSync({ bitDepth: 10 }), {
    message: /10-bit.*not supported on Windows/,
  })
})

onWinCodec('encodes transparent rgba -> heic (alpha flattened to opaque)', async () => {
  const WIDTH = 32
  const HEIGHT = 32
  const buf = Transformer.fromRgbaPixels(alphaRamp(WIDTH, HEIGHT), WIDTH, HEIGHT).heicSync()
  t.true(Buffer.isBuffer(buf))
  t.true(buf.length > 0)
  const meta = await new Transformer(Buffer.from(buf)).metadata()
  t.is(meta.format, 'heic')
  t.is(meta.width, WIDTH)
  t.is(meta.height, HEIGHT)
  const raw = new Transformer(Buffer.from(buf)).rawPixelsSync()
  t.is(raw.length, WIDTH * HEIGHT * 4)
  const leftAlpha = raw[(Math.floor(HEIGHT / 2) * WIDTH) * 4 + 3]
  t.true(leftAlpha > 200, `alpha should be flattened to opaque, got ${leftAlpha}`)
})

onWinCodec('decodes wide-gamut (Display-P3) heic into sRGB', () => {
  const raw = new Transformer(HEIC_10BIT).rawPixelsSync()
  const W = 256
  t.is(raw.length, W * 256 * 4)
  const i = (128 * W + 32) * 4
  const r = raw[i]
  const g = raw[i + 1]
  t.true(r < 16, `P3->sRGB should drive red toward 0 at the green pixel, got r=${r}`)
  t.true(g > 100, `green channel should stay saturated, got g=${g}`)
  t.true(r < g, `expected a green pixel (r < g), got r=${r} g=${g}`)
})

onWinNoCodec('heic encode rejected without the OS codec', async () => {
  await t.throwsAsync(() => new Transformer(PNG).heic())
})

offHeic('heic encode rejected off macOS/Windows', async () => {
  await t.throwsAsync(() => new Transformer(PNG).heic(), {
    message: /only available on macOS and Windows/,
  })
})

// --- not in upstream's spec: parity with @napi-rs/image on this host ---

const outcome = async (f) => {
  try {
    const v = await f()
    return { ok: true, v }
  } catch (e) {
    return { ok: false, message: e.message, code: e.code }
  }
}

// (The WebAssembly build is compared on Linux only: elsewhere upstream's native binding has the OS codec.)
(isX64Mac || (isWasm && os.platform() !== 'linux') ? skip : test)('HEIC errors and results match @napi-rs/image on this host', async () => {
  const cases = [
    ['metadata', (T) => new T(HEIC).metadata()],
    ['metadata 10-bit', (T) => new T(HEIC_10BIT).metadata()],
    ['metadata rot90', (T) => new T(HEIC_ROT90).metadata()],
    ['heic()', (T) => new T(PNG).heic()],
    ['heicSync({bitDepth: 10})', (T) => new T(PNG).heicSync({ bitDepth: 10 })],
    ['heicSync() of a fromRgbaPixels source', (T) => T.fromRgbaPixels(Buffer.alloc(4 * 4 * 4, 255), 4, 4).heicSync()],
  ]
  for (const [name, f] of cases) {
    const ours = await outcome(() => f(Transformer))
    const theirs = await outcome(() => f(upstream.Transformer))
    t.is(ours.ok, theirs.ok, `${name}: ${ours.message ?? 'ok'} vs ${theirs.message ?? 'ok'}`)
    if (!ours.ok) {
      t.is(ours.message, theirs.message, name)
      t.is(ours.code, theirs.code, name)
    } else if (!Buffer.isBuffer(ours.v)) {
      // Metadata: same shape (exif aside, which neither reads from HEIC).
      for (const k of ['width', 'height', 'format', 'colorType', 'orientation']) t.is(ours.v[k], theirs.v[k], `${name}: ${k}`)
    }
  }
})

test('an AVIF brand keeps a HEIF-branded file off the HEIC path', async () => {
  // `mif1` major brand with an `avif` compatible brand: libavif's, not the OS codec's.
  const ftyp = Buffer.from('00000018667479706d69663100000000617669666d696631', 'hex')
  for (const T of [Transformer, upstream.Transformer]) {
    await assert.rejects(() => new T(ftyp).metadata(), (e) => {
      assert.doesNotMatch(e.message, /HEIC/)
      return true
    })
  }
})
