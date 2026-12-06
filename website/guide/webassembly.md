# WebAssembly & browsers

`@hunghg255/napi-zig-image-wasm32-wasi-threads` is the whole library compiled to
WebAssembly with threads (shared memory and wasi-threads, like upstream's
`wasm32-wasip1-threads` build), run by [emnapi](https://github.com/toyobayashi/emnapi).
It has every codec and operation of the native build, with byte for byte
the same output.

## Node.js, Bun and Deno

`index.js` loads it where no native binary fits, or first with
`NAPI_ZIG_IMAGE_FORCE_WASI=1` (upstream's `NAPI_RS_FORCE_WASI` works too;
`=error` loads nothing else). Your code does not change; only
`__napiBindingTarget` reads `'wasm32-wasi'` instead of `'native'`.

```sh
npm i @hunghg255/napi-zig-image @hunghg255/napi-zig-image-wasm32-wasi-threads
NAPI_ZIG_IMAGE_FORCE_WASI=error node app.mjs
```

## Browsers

`import { Transformer } from '@hunghg255/napi-zig-image'` resolves to `browser.mjs`
(the `"browser"` condition), which instantiates the wasm module on import.
Three things are needed:

1. **A cross-origin isolated page.** Threads share one
   `WebAssembly.Memory`, which is a `SharedArrayBuffer`, and browsers only
   allow that when the page is served with

   ```http
   Cross-Origin-Opener-Policy: same-origin
   Cross-Origin-Embedder-Policy: require-corp
   ```

2. **A module Worker.** The async methods run on wasm threads (Web
   Workers), and a page's main thread may not block waiting for them. Import
   the package in a worker and send it the bytes.

3. **A `Buffer` on `globalThis`**, set before the import: the encoders
   return Buffers, which emnapi creates with `globalThis.Buffer`. The
   [`buffer`](https://www.npmjs.com/package/buffer) package does, as
   upstream's README says.

```js
// main.js
const worker = new Worker(new URL('./image-worker.js', import.meta.url), { type: 'module' })
worker.postMessage(await file.arrayBuffer())
worker.onmessage = ({ data }) => {
  img.src = URL.createObjectURL(new Blob([data], { type: 'image/webp' }))
}
```

```js
// image-worker.js
import { Buffer } from 'buffer'
globalThis.Buffer = Buffer
// A dynamic import, so that it runs after the line above.
const { Transformer, ResizeFilterType } = await import('@hunghg255/napi-zig-image')

self.onmessage = async ({ data }) => {
  const webp = await new Transformer(new Uint8Array(data))
    .resize(800, null, ResizeFilterType.Lanczos3)
    .webp(80)
  // A copy in an ArrayBuffer of its own, which can be transferred.
  const bytes = new Uint8Array(webp)
  self.postMessage(bytes.buffer, [bytes.buffer])
}
```

::: tip A Buffer without the package
emnapi only calls `Buffer.from` and checks `instanceof`, so a few lines do
when you would rather not bundle `buffer`:

```js
globalThis.Buffer ??= class Buffer extends Uint8Array {
  static from(value, offset, length) {
    return ArrayBuffer.isView(value) ? new Buffer(value) : new Buffer(value, offset, length)
  }
  static isBuffer(value) {
    return value instanceof Buffer
  }
}
```
:::

### Bundlers

The loader finds the `.wasm` and its thread worker with
`new URL('./…', import.meta.url)`, the pattern Vite and webpack recognise:
they copy both files and rewrite the URLs, with no configuration. esbuild
and Rollup leave such URLs alone; for them the package has
`@hunghg255/napi-zig-image/wasm32-wasi-threads/load` (a `load()` that takes the
URLs), `/wasm` (the module, to import as an asset) and `/worker` (the
thread worker, to bundle as an entry point of its own). See napi-zig's
WebAssembly guide for the details.

In development, Vite needs the headers too:

```js
// vite.config.js
export default {
  server: {
    headers: {
      'Cross-Origin-Opener-Policy': 'same-origin',
      'Cross-Origin-Embedder-Policy': 'require-corp',
    },
  },
  worker: { format: 'es' },
}
```

### Hosts that cannot set headers

GitHub Pages, and other static hosts, cannot send COOP / COEP headers.
[coi-serviceworker](https://github.com/gzuidhof/coi-serviceworker) fills
the gap: a small script that registers itself as a service worker, adds
the two headers to every response, and reloads the page once. This site
does exactly that for the [demo](../demo): it serves
`coi-serviceworker.js` from the site's root and adds it to the page when
`crossOriginIsolated` is false.

```html
<!-- served from the root of the site, so that it controls every page -->
<script src="/coi-serviceworker.js"></script>
```

With `require-corp`, every cross-origin resource of the page (fonts,
images, scripts from a CDN) must send `Cross-Origin-Resource-Policy` or
CORS headers. Self-hosting them is the simple way out.

## What differs from the native build {#native-differences}

- **HEIC** fails with upstream's message ("only supported on macOS and
  Windows"), as in upstream's wasm build: there is no OS codec.
- **SVG text** is not drawn: there are no system fonts (upstream's wasm
  build finds none either). `<image>` elements with a file path are
  skipped: the module is given no directory.
- `resize()` with Lanczos3 can land 1 level apart from the native build:
  `sin` and `cos` come from wasi-libc (musl) instead of glibc. Upstream's
  wasm build differs from its native one the same way, and from this one
  not at all.
- `losslessCompressPng()`, `pngQuantize()` and AVIF encoding use one thread
  per call (a wasm thread is a JS worker); concurrent calls run on the pool
  of 4 threads.
- `compressJpeg`, `losslessCompressPng` and `pngQuantize` work; upstream
  skips their tests on wasm.

`npm run test:wasm` runs the whole test suite against the WebAssembly
build: 333 tests pass.

## Size, speed and support

The module is about 8.8 MB (2.6 MB gzipped); upstream's is 12.2 MB
(4.2 MB). It is built with SIMD128 (libwebp, Highway / libjxl and the Zig
`@Vector` kernels) and the exception-handling proposal (setjmp / longjmp
in libjpeg, libaom and FreeType's rasterizer), which every engine with wasm
threads supports: Node.js 22+, Chrome 95+, Firefox 100+, Safari 16.4+. Its
memory grows up to 4 GiB.

Every `Transformer` tells the JS engine how much of that memory it holds
(its input, decoded pixels and overlays), and so does every returned
`Buffer` (a view of the module's memory), so that the garbage collector
collects them in time. emnapi's `napi_adjust_external_memory` only counts
those bytes, so the count is mirrored by untouched 32 MiB `ArrayBuffer`s,
which the engine does count (they take address space, not RSS). A
long-running loop such as `await Transformer.fromSvg(svg).rawPixels()`
used to stop with "Out of memory" after about 125 calls (upstream's wasm
build still does); it now runs on at a few hundred MB. Finalizers only run
when the event loop turns: a loop of `*Sync()` calls that never awaits
holds every `Transformer` it makes until it yields.

It runs about 2-4× slower than the native build, and on par with or faster
than upstream's wasm build; see the
[WebAssembly benchmarks](../benchmarks#webassembly).
