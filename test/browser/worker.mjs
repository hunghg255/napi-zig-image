// What the page's worker does: import '@hunghg255/napi-zig-image' (its browser entry,
// browser.mjs, which loads the @hunghg255/napi-zig-image-wasm32-wasi-threads package)
// and resize + encode the test fixture, synchronously and on the wasm
// threads (the async methods).

// The encoders return Buffers, which emnapi makes with `globalThis.Buffer`:
// a browser app sets one up before it imports the package (the `buffer`
// package, as upstream's README says). This is the little emnapi uses.
globalThis.Buffer ??= class Buffer extends Uint8Array {
  static from(value, offset, length) {
    return ArrayBuffer.isView(value) ? new Buffer(value) : new Buffer(value, offset, length)
  }
  static isBuffer(value) {
    return value instanceof Buffer
  }
}
const { Transformer, ResizeFilterType, __napiBindingTarget } = await import('@hunghg255/napi-zig-image')

const magic = (bytes, ...expected) => expected.every((b, i) => bytes[i] === b)

async function main() {
  const input = new Uint8Array(await (await fetch('/test/fixtures/un-optimized.png')).arrayBuffer())
  const report = { ok: true, isolated: self.crossOriginIsolated, target: __napiBindingTarget }
  report.metadata = new Transformer(input).metadataSync()
  const webp = await new Transformer(input).resize(256, null, ResizeFilterType.Lanczos3).webp(75)
  report.webp = { length: webp.length, magic: magic(webp, 0x52, 0x49, 0x46, 0x46) }
  const jpeg = new Transformer(input).resize(128).jpegSync(80)
  report.jpeg = { length: jpeg.length, magic: magic(jpeg, 0xff, 0xd8, 0xff) }
  const png = await new Transformer(input).resize(64, 64).png()
  report.png = { length: png.length, magic: magic(png, 0x89, 0x50, 0x4e, 0x47) }
  // Four tasks at once, on the pool of wasm threads.
  const avifs = await Promise.all([1, 2, 3, 4].map((n) => new Transformer(input).resize(32 * n).avif({ quality: 50 })))
  report.avif = avifs.map((a) => new Transformer(a).metadataSync().width)
  report.decoded = new Transformer(webp).metadataSync()
  return report
}

main().then(
  (report) => postMessage(report),
  (err) => postMessage({ ok: false, error: String((err && err.stack) || err) }),
)
