/// <reference lib="webworker" />
// The demo's module worker: loads napi-zig-image (its browser entry,
// browser.mjs, which instantiates the wasm32-wasi-threads build) and runs
// the jobs the page sends. The async methods run on the build's own pool of
// wasm threads (more workers); this one only waits for them, so the page's
// main thread never blocks.
import type { Job, Op, OutputSpec, WorkerRequest, WorkerResponse, ImageInfo } from './types'

// The encoders return Buffers, which emnapi makes with `globalThis.Buffer`:
// an app sets one up before it imports the package (the `buffer` package
// does). This is the little emnapi uses, as in test/browser/worker.mjs.
;(globalThis as any).Buffer ??= class Buffer extends Uint8Array {
  static from(value: any, offset?: number, length?: number) {
    return ArrayBuffer.isView(value) ? new Buffer(value as Uint8Array) : new Buffer(value, offset, length)
  }
  static isBuffer(value: unknown) {
    return value instanceof Buffer
  }
}

let lib: any = null

const post = (message: WorkerResponse, transfer: Transferable[] = []) => (self as DedicatedWorkerGlobalScope).postMessage(message, transfer)

/** A copy in a fresh (transferable, not shared) ArrayBuffer. */
const own = (bytes: Uint8Array) => {
  const copy = new Uint8Array(bytes.length)
  copy.set(bytes)
  return copy.buffer
}

const sniff = (b: Uint8Array): { format: string; mime: string } => {
  if (b[0] === 0x47 && b[1] === 0x49 && b[2] === 0x46) return { format: 'gif', mime: 'image/gif' }
  if (b[4] === 0x66 && b[5] === 0x74 && b[6] === 0x79 && b[7] === 0x70) return { format: 'heic', mime: 'image/heic' }
  return { format: 'image', mime: '' }
}

// A preview for formats the browser cannot show (TIFF, HDR, JPEG XL...):
// lossless WebP, which takes every colour type (PNG has no 32-bit float).
const preview = async (t: any) => own(await t.webpLossless())

const BROWSER_SHOWS = new Set(['png', 'jpeg', 'webp', 'avif', 'gif', 'bmp', 'ico', 'svg'])

/**
 * A Transformer for the job's input. Formats the library does not decode
 * (GIF, as upstream; HEIC outside macOS / Windows) are decoded by the
 * browser and handed over as RGBA with Transformer.fromRgbaPixels().
 */
async function open(job: Pick<Job, 'input' | 'isSvg' | 'svgBackground'>) {
  const { Transformer } = lib
  const bytes = new Uint8Array(job.input)
  if (job.isSvg) {
    // (A string or the bytes, svgz included.)
    return { make: () => Transformer.fromSvg(bytes, job.svgBackground || null), decodedBy: 'library' as const, format: 'svg' }
  }
  try {
    const meta = await new Transformer(bytes).metadata()
    return { make: () => new Transformer(bytes), decodedBy: 'library' as const, format: meta.format as string }
  } catch (err) {
    let bitmap: ImageBitmap
    try {
      bitmap = await createImageBitmap(new Blob([bytes], { type: sniff(bytes).mime }))
    } catch {
      throw err
    }
    const canvas = new OffscreenCanvas(bitmap.width, bitmap.height)
    const ctx = canvas.getContext('2d')!
    ctx.drawImage(bitmap, 0, 0)
    const rgba = ctx.getImageData(0, 0, bitmap.width, bitmap.height).data
    const { width, height } = bitmap
    bitmap.close()
    return {
      make: () => Transformer.fromRgbaPixels(rgba, width, height),
      decodedBy: 'browser' as const,
      format: sniff(bytes).format,
      reason: String((err as Error)?.message ?? err),
    }
  }
}

function apply(t: any, op: Op) {
  switch (op.type) {
    case 'rotate':
      return op.orientation ? t.rotate(op.orientation) : t.rotate()
    case 'resize':
      return t.resize({ width: op.width, ...(op.height ? { height: op.height } : {}), filter: op.filter, fit: op.fit })
    case 'fastResize':
      return t.fastResize({ width: op.width, ...(op.height ? { height: op.height } : {}), filter: op.filter, fit: op.fit })
    case 'crop':
      return t.crop(op.x, op.y, op.width, op.height)
    case 'blur':
      return t.blur(op.sigma)
    case 'unsharpen':
      return t.unsharpen(op.sigma, op.threshold)
    case 'grayscale':
      return t.grayscale()
    case 'invert':
      return t.invert()
    case 'adjustContrast':
      return t.adjustContrast(op.value)
    case 'brighten':
      return t.brighten(op.value)
    case 'huerotate':
      return t.huerotate(op.value)
    case 'opacity':
      return t.opacity(op.value)
  }
}

async function encode(t: any, out: OutputSpec, source: { bytes: Uint8Array; format: string; untouched: boolean }, signal: AbortSignal) {
  const { losslessCompressPng, pngQuantize, compressJpeg } = lib
  switch (out.format) {
    case 'png':
      return t.png({ compressionType: out.compressionType, filterType: out.filterType }, signal)
    case 'jpeg':
      return t.jpeg(out.quality, signal)
    case 'webp':
      return t.webp(out.quality, signal)
    case 'webpLossless':
      return t.webpLossless(signal)
    case 'avif':
      return t.avif({ quality: out.quality, speed: out.speed, chromaSubsampling: out.chromaSubsampling }, signal)
    case 'bmp':
    case 'tiff':
    case 'ico':
    case 'pnm':
    case 'tga':
      return t[out.format](signal)
    case 'losslessCompressPng': {
      const png = source.untouched && source.format === 'png' ? source.bytes : await t.png(null, signal)
      return losslessCompressPng(png, { strip: out.strip }, signal)
    }
    case 'pngQuantize': {
      const png = source.untouched && source.format === 'png' ? source.bytes : await t.png(null, signal)
      return pngQuantize(png, { minQuality: out.minQuality, maxQuality: out.maxQuality, speed: out.speed, ...(out.colors ? { colors: out.colors } : {}) }, signal)
    }
    case 'compressJpeg': {
      const jpeg = source.untouched && source.format === 'jpeg' ? source.bytes : await t.jpeg(100, signal)
      return compressJpeg(jpeg, out.quality < 100 ? { quality: out.quality } : {}, signal)
    }
  }
}

/** What the page shows for an image: its metadata, plus a PNG to display when the browser cannot show the format itself. */
async function describe(bytes: Uint8Array, format?: string): Promise<ImageInfo> {
  const { Transformer } = lib
  try {
    const meta = new Transformer(bytes).metadataSync(true)
    const fmt = format ?? meta.format
    const info: ImageInfo = { width: meta.width, height: meta.height, format: fmt, orientation: meta.orientation ?? null }
    if (!BROWSER_SHOWS.has(fmt)) info.preview = await preview(new Transformer(bytes))
    return info
  } catch {
    return { width: 0, height: 0, format: format ?? 'unknown', orientation: null }
  }
}

const jobs = new Map<number, AbortController>()

self.onmessage = async (event: MessageEvent<WorkerRequest>) => {
  const msg = event.data
  if (msg.type === 'init') {
    const started = performance.now()
    try {
      lib = await import(/* @vite-ignore */ msg.entry)
      post({ type: 'ready', target: lib.__napiBindingTarget, ms: performance.now() - started, isolated: self.crossOriginIsolated })
    } catch (err) {
      post({ type: 'fatal', error: String((err as Error)?.stack ?? err) })
    }
    return
  }
  if (msg.type === 'cancel') {
    jobs.get(msg.id)?.abort()
    return
  }
  if (msg.type === 'inspect') {
    try {
      const opened = await open(msg)
      const t = opened.make()
      const meta = await t.metadata(true)
      const info: ImageInfo = { width: meta.width, height: meta.height, format: opened.format, orientation: meta.orientation ?? null }
      if (opened.decodedBy === 'browser') info.decodedBy = 'browser'
      if (!msg.isSvg && !BROWSER_SHOWS.has(opened.format)) info.preview = await preview(opened.make())
      post({ type: 'inspected', id: msg.id, info }, info.preview ? [info.preview] : [])
    } catch (err) {
      post({ type: 'error', id: msg.id, error: String((err as Error)?.message ?? err) })
    }
    return
  }
  if (msg.type === 'run') {
    const job = msg.job
    const controller = new AbortController()
    jobs.set(job.id, controller)
    try {
      const opened = await open(job)
      const started = performance.now()
      let t = opened.make()
      for (const op of job.ops) t = apply(t, op)
      const output: Uint8Array = await encode(t, job.output, { bytes: new Uint8Array(job.input), format: opened.format, untouched: job.ops.length === 0 && opened.decodedBy === 'library' }, controller.signal)
      const ms = performance.now() - started
      const bytes = own(output)
      const info = await describe(output)
      const transfer: Transferable[] = [bytes]
      if (info.preview) transfer.push(info.preview)
      post({ type: 'result', id: job.id, output: bytes, ms, info }, transfer)
    } catch (err) {
      post({ type: 'error', id: job.id, error: String((err as Error)?.message ?? err) })
    } finally {
      jobs.delete(job.id)
    }
  }
}
