# Getting started

napi-zig-image decodes, transforms and encodes images. Its API is the one of
[`@napi-rs/image`](https://github.com/Brooooooklyn/Image) 1.16.0: if you use
that package today, changing the import is the whole migration.

## Install

::: code-group

```sh [npm]
npm i @hunghg255/napi-zig-image
```

```sh [pnpm]
pnpm add @hunghg255/napi-zig-image
```

```sh [yarn]
yarn add @hunghg255/napi-zig-image
```

```sh [bun]
bun add @hunghg255/napi-zig-image
```

:::

The package installs a prebuilt binary for your platform as an optional
dependency: Linux x64 and arm64 (glibc and musl), macOS x64 and arm64,
Windows x64 and arm64. Where none fits, it loads the WebAssembly build,
`@hunghg255/napi-zig-image-wasm32-wasi-threads`, instead (install that package
explicitly on such a platform). Node.js 22 or later is required.

## Node.js

```js
import { readFile, writeFile } from 'node:fs/promises'
import { Transformer, ResizeFilterType } from '@hunghg255/napi-zig-image'

const input = await readFile('photo.jpg')

const webp = await new Transformer(input)
  .rotate()                                   // apply the EXIF orientation
  .resize(1200, null, ResizeFilterType.Lanczos3)
  .webp(80)

await writeFile('photo.webp', webp)
```

CommonJS works the same way:

```js
const { Transformer } = require('@hunghg255/napi-zig-image')
```

### How a Transformer works

`new Transformer(bytes)` takes an encoded image (PNG, JPEG, WebP, AVIF,
JPEG XL, TIFF, BMP, ICO, PNM, DDS, HDR; HEIC on macOS and Windows). The
operations (`rotate`, `resize`, `crop`, `blur`, ...) return the same
Transformer, so they chain; nothing happens until an output method runs
them all: `png()`, `jpeg()`, `webp()`, `avif()`, `rawPixels()` and the
others.

Every output method comes in two forms:

- **async**, `webp(80)`: returns a `Promise<Buffer>`; the work runs on a
  thread pool, off the JavaScript thread. Most of them take an
  `AbortSignal` as their last argument.
- **sync**, `webpSync(80)`: returns the `Buffer` and blocks until done.

```js
const meta = await new Transformer(input).metadata(true)
// { width: 1024, height: 681, format: 'jpeg', colorType: 2, orientation: 6, exif: {...} }

const controller = new AbortController()
const png = await new Transformer(input).png(null, controller.signal)
```

SVG is rasterized with `Transformer.fromSvg()`, and raw RGBA pixels come in
through `Transformer.fromRgbaPixels()`:

```js
const logo = Transformer.fromSvg(svgText, 'rgba(255, 255, 255, 0.8)')
const thumb = await logo.resize(256).png()

const fromCanvas = Transformer.fromRgbaPixels(imageData.data, imageData.width, imageData.height)
```

The optimizers are plain functions on encoded files:

```js
import { losslessCompressPng, pngQuantize, compressJpeg } from '@hunghg255/napi-zig-image'

const smallerPng = await losslessCompressPng(png)          // oxipng, lossless
const palettePng = await pngQuantize(png, { maxQuality: 80 }) // 256 colours or fewer
const smallerJpeg = await compressJpeg(jpeg)               // mozjpeg, lossless transcode
```

See the [Transformer reference](../reference/transformer) and the
[optimizers](../reference/optimizers) for every method and option.

## Bun

Bun loads Node-API addons, so the same code runs unchanged:

```sh
bun add @hunghg255/napi-zig-image
bun run resize.ts
```

## Deno

Import it through an `npm:` specifier. Loading a native addon needs FFI
permission (the CI smoke test runs with `-A`):

```ts
import { Transformer } from 'npm:@hunghg255/napi-zig-image'

const input = await Deno.readFile('photo.jpg')
const avif = await new Transformer(input).resize(800).avif({ quality: 60 })
await Deno.writeFile('photo.avif', avif)
```

```sh
deno run --allow-read --allow-write --allow-ffi --allow-env main.ts
```

## Browsers

In a browser, `import '@hunghg255/napi-zig-image'` resolves to the WebAssembly build
(the `"browser"` export condition). It needs a cross-origin isolated page
and is best used from a Web Worker; the
[WebAssembly guide](./webassembly) has the details, and the
[live demo](../demo) runs it on this site.

## Which build loaded?

`__napiBindingTarget` says which build is running: `'native'`, or
`'wasm32-wasi'` for the threaded WebAssembly build (upstream's name for it).

```js
import { __napiBindingTarget } from '@hunghg255/napi-zig-image'
console.log(__napiBindingTarget) // 'native'
```

| Environment variable | Effect |
| --- | --- |
| `NAPI_ZIG_IMAGE_FORCE_WASI=1` | Try the WebAssembly build first, then the native one. |
| `NAPI_ZIG_IMAGE_FORCE_WASI=error` | Only the WebAssembly build; fail if it is not installed. |
| `NAPI_RS_FORCE_WASI` | Upstream's name for the same switch; read as well. |
| `NZI_SIMD=baseline` or `x86-64-v3` | Cap the SIMD level of the x86-64 kernels (the output bytes are the same at every level). |

## TypeScript

The package ships its declarations (`index.d.ts`, and `index.d.mts` for
ES modules), the same as upstream's: enums are real enums, options are
typed interfaces. See [Enums & option types](../reference/types).
