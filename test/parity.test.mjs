// Same input, same calls: this port against @napi-rs/image itself, for
// what upstream checks with snapshots or not at all. PNG decoding and
// every pixel operation are expected to give the same bytes; JPEG goes
// through a different decoder (libjpeg-turbo here, zune-jpeg upstream),
// so JPEG inputs are compared with a tolerance.
import { test } from 'node:test'
import assert from 'node:assert/strict'

import * as upstream from '@napi-rs/image'
import * as zig from '../index.mjs'
import { PNG, JPEG, WITH_EXIF_JPG } from './helpers.mjs'

const ops = {
  none: (t) => t,
  'rotate()': (t) => t.rotate(),
  'rotate(MirrorHorizontalAndRotate270Cw)': (t) => t.rotate(5),
  'rotate(Rotate90Cw)': (t) => t.rotate(6),
  grayscale: (t) => t.grayscale(),
  invert: (t) => t.invert(),
  'adjustContrast(30)': (t) => t.adjustContrast(30),
  'adjustContrast(-40)': (t) => t.adjustContrast(-40),
  'brighten(40)': (t) => t.brighten(40),
  'brighten(-40)': (t) => t.brighten(-40),
  'huerotate(90)': (t) => t.huerotate(90),
  'huerotate(-160)': (t) => t.huerotate(-160),
  'opacity(0.5)': (t) => t.opacity(0.5),
  crop: (t) => t.crop(10, 20, 300, 200),
  'crop (clamped)': (t) => t.crop(1000, 600, 300, 200),
  'blur(3)': (t) => t.blur(3),
  'blur(0)': (t) => t.blur(0),
  'unsharpen(2, 5)': (t) => t.unsharpen(2, 5),
  'filter3x3 (sharpen)': (t) => t.filter3x3([0, -1, 0, -1, 5, -1, 0, -1, 0]),
  'filter3x3 (gaussian)': (t) => t.filter3x3([1, 2, 1, 2, 4, 2, 1, 2, 1]),
  'resize(300)': (t) => t.resize(300),
  'resize Nearest Fill': (t) => t.resize(300, 200, 0, 1),
  'resize Triangle Cover': (t) => t.resize({ width: 250, height: 250, filter: 1, fit: 0 }),
  'resize CatmullRom Inside': (t) => t.resize(300, 400, 2, 2),
  'resize Gaussian Fill': (t) => t.resize(700, 300, 3, 1),
  'resize Lanczos3 up': (t) => t.resize(1500, 900, 4, 1),
  'fastResize(300)': (t) => t.fastResize({ width: 300 }),
  'fastResize Box Cover': (t) => t.fastResize({ width: 256, height: 256, filter: 0, fit: 0 }),
  'fastResize Bilinear Fill': (t) => t.fastResize({ width: 256, height: 100, filter: 1, fit: 1 }),
  'fastResize Hamming Inside': (t) => t.fastResize({ width: 300, height: 300, filter: 2, fit: 2 }),
  'fastResize CatmullRom up': (t) => t.fastResize({ width: 1300, filter: 3, fit: 1 }),
  'fastResize Mitchell Cover': (t) => t.fastResize({ width: 333, height: 211, filter: 4, fit: 0 }),
  'fastResize same size': (t) => t.fastResize({ width: 1024, height: 681, fit: 1 }),
  chain: (t) => t.rotate().resize(400).grayscale().blur(1).brighten(10).crop(5, 5, 100, 100),
  'value filters + opacity': (t) => t.invert().adjustContrast(20).huerotate(45).opacity(0.7),
}

function diff(a, b) {
  assert.equal(a.length, b.length, 'same length')
  let max = 0
  let n = 0
  for (let i = 0; i < a.length; i++) {
    const d = Math.abs(a[i] - b[i])
    if (d) n++
    if (d > max) max = d
  }
  return { max, fraction: n / a.length }
}

function run(lib, input, op) {
  const t = op(new lib.Transformer(input))
  return { raw: t.rawPixelsSync(), meta: t.metadataSync() }
}

for (const [name, op] of Object.entries(ops)) {
  test(`PNG ${name}: same pixels as @napi-rs/image`, () => {
    const a = run(zig, PNG, op)
    const b = run(upstream, PNG, op)
    assert.deepEqual(a.meta, b.meta)
    const { max } = diff(a.raw, b.raw)
    // unsharpen: identical on Linux x64 (natively and in wasm). Elsewhere
    // upstream's f32 Gaussian rounds through the platform's `exp`, and on
    // arm64 it fuses its multiply-adds, which a wasm build does not: a few
    // samples can land 1 apart. huerotate: upstream's
    // cos/sin come from the platform's libm (MSVC's on Windows, where a few
    // samples land 1 apart); ours are Zig's, the same everywhere.
    // WebAssembly: sin / cos come from wasi-libc (musl), not glibc, for the
    // Lanczos3 weights; upstream's own wasm build lands 1 apart from its
    // native one on the same pixels.
    const tolerance =
      (name.startsWith('unsharpen') && !(process.platform === 'linux' && process.arch === 'x64')) ||
      (name.includes('value filters') && process.platform === 'win32') ||
      (zig.__napiBindingTarget !== 'native' && name.includes('Lanczos3'))
        ? 1
        : 0
    assert.ok(max <= tolerance, `max difference ${max}`)
  })
}

for (const [label, input, maxDiff] of [
  ['JPEG', JPEG, 16],
  ['JPEG (EXIF)', WITH_EXIF_JPG, 20],
]) {
  for (const name of ['none', 'rotate()', 'resize(300)', 'fastResize(300)', 'blur(3)', 'chain']) {
    test(`${label} ${name}: close to @napi-rs/image (different JPEG decoder)`, () => {
      const a = run(zig, input, ops[name])
      const b = run(upstream, input, ops[name])
      assert.deepEqual(a.meta, b.meta)
      const { max, fraction } = diff(a.raw, b.raw)
      assert.ok(max <= maxDiff, `max difference ${max}`)
      assert.ok(fraction < 0.35, `${(fraction * 100).toFixed(2)}% of samples differ`)
    })
  }
}

test('metadata(true) matches upstream (exif, orientation, format, colorType)', async () => {
  for (const input of [PNG, JPEG, WITH_EXIF_JPG]) {
    assert.deepEqual(await new zig.Transformer(input).metadata(true), await new upstream.Transformer(input).metadata(true))
    assert.deepEqual(new zig.Transformer(input).rotate().metadataSync(true), new upstream.Transformer(input).rotate().metadataSync(true))
  }
})

test('the enums have upstream values', () => {
  for (const name of [
    'ResizeFilterType',
    'ResizeFit',
    'FastResizeFilter',
    'JsColorType',
    'Orientation',
    'BlendMode',
    'Gravity',
    'CompressionType',
    'FilterType',
    'ChromaSubsampling',
    'PngRowFilter',
  ]) {
    assert.deepEqual({ ...zig[name] }, { ...upstream[name] }, name)
  }
})

const decodePixels = (lib, buf) => new lib.Transformer(buf).rawPixelsSync()

test('PNG encoding is lossless for every filter and compression', () => {
  const t = new zig.Transformer(PNG)
  const pixels = t.rawPixelsSync()
  for (const compressionType of [0, 1, 2]) {
    for (const filterType of [0, 1, 2, 3, 4, 5]) {
      const out = t.pngSync({ compressionType, filterType })
      assert.ok(decodePixels(upstream, out).equals(pixels), `compression ${compressionType} filter ${filterType}`)
    }
  }
})

test('PNG with fast compression is byte-identical to upstream (fdeflate)', () => {
  // RGBA, RGB from a JPEG (decoded by upstream, so the pixels are the same),
  // gray, and noise (stored blocks: fdeflate's output would be larger).
  const noise = Buffer.alloc(97 * 61 * 4)
  for (let i = 0, x = 1; i < noise.length; i++) noise[i] = (x = (x * 1103515245 + 12345) >>> 0) >>> 24
  const inputs = [PNG, new upstream.Transformer(JPEG).pngSync(), upstream.Transformer.fromRgbaPixels(noise, 97, 61).pngSync()]
  for (const input of inputs) {
    for (const gray of [false, true]) {
      for (const filterType of [0, 1, 2, 3, 4, 5]) {
        const [a, b] = [zig, upstream].map((lib) => {
          const t = new lib.Transformer(input)
          return (gray ? t.grayscale() : t).pngSync({ compressionType: 1, filterType })
        })
        assert.ok(Buffer.from(a).equals(Buffer.from(b)), `gray ${gray} filter ${filterType}`)
      }
    }
  }
})

test('PNG of every color type round-trips through upstream', async () => {
  // grayscale -> La8, and RGB from a JPEG.
  for (const t of [new zig.Transformer(PNG).grayscale(), new zig.Transformer(JPEG), new zig.Transformer(JPEG).grayscale()]) {
    const raw = t.rawPixelsSync()
    const png = await t.png()
    assert.ok(decodePixels(upstream, png).equals(raw))
    assert.deepEqual(new upstream.Transformer(png).metadataSync().colorType, t.metadataSync().colorType)
  }
})

test('JPEG and WebP outputs decode with upstream to the same size and close pixels', () => {
  const t = new zig.Transformer(PNG)
  const rgb = new zig.Transformer(PNG).rawPixelsSync()
  for (const [name, buf] of [
    ['jpeg', t.jpegSync(90)],
    ['webp', t.webpSync(90)],
    ['webpLossless', t.webpLosslessSync()],
  ]) {
    const meta = new upstream.Transformer(buf).metadataSync()
    const channels = meta.colorType === zig.JsColorType.Rgba8 ? 4 : 3
    assert.equal(meta.width, 1024, name)
    assert.equal(meta.height, 681, name)
    const decoded = decodePixels(upstream, buf)
    let sum = 0
    const n = 1024 * 681
    for (let i = 0; i < n; i++) {
      for (let c = 0; c < 3; c++) sum += Math.abs(decoded[i * channels + c] - rgb[i * 4 + c])
    }
    const mean = sum / (n * 3)
    if (name === 'webpLossless') assert.equal(mean, 0, name)
    else assert.ok(mean < 3, `${name}: mean difference ${mean}`)
  }
})

test('errors carry upstream messages and codes', async () => {
  const bad = Buffer.from('not an image at all')
  assert.throws(() => new zig.Transformer(bad).metadataSync(), {
    message: 'Guess format from input image failed The image format could not be determined',
    code: 'InvalidArg',
  })
  await assert.rejects(() => new zig.Transformer(bad).png(), { code: 'InvalidArg' })
  assert.throws(() => zig.Transformer.fromRgbaPixels(new Uint8Array(3), 1, 1), {
    message: 'Input buffer is not matched the width and height',
    code: 'InvalidArg',
  })
  assert.throws(() => new zig.Transformer(PNG).filter3x3([1, 2, 3]), { message: 'filter must be 3 x 3', code: 'InvalidArg' })
  assert.throws(() => new zig.Transformer(PNG).composite(PNG, { left: 0 }), {
    message: 'composite: `left` and `top` must be provided together',
  })
  // Same messages from upstream.
  assert.throws(() => new upstream.Transformer(bad).metadataSync(), {
    message: 'Guess format from input image failed The image format could not be determined',
  })
  assert.throws(() => upstream.Transformer.fromRgbaPixels(new Uint8Array(3), 1, 1), {
    message: 'Input buffer is not matched the width and height',
  })
})

test('an aborted signal rejects with its reason', async () => {
  const controller = new AbortController()
  controller.abort(new Error('stop'))
  await assert.rejects(() => new zig.Transformer(PNG).png(null, controller.signal), /stop/)
  await assert.rejects(() => new zig.Transformer(PNG).metadata(false, controller.signal), /stop/)
})

test('many concurrent tasks on one Transformer share a single decode', async () => {
  const t = new zig.Transformer(PNG).resize(128)
  const outs = await Promise.all(Array.from({ length: 16 }, () => t.rawPixels()))
  for (const o of outs) assert.ok(o.equals(outs[0]))
})
