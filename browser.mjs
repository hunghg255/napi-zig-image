// Browsers and bundlers (the "browser" export of package.json): the
// threaded WebAssembly build (@hunghg255/napi-zig-image-wasm32-wasi-threads),
// instantiated on import. Node.js, Bun and Deno load index.js instead
// (native binary first, WebAssembly as the fallback).
//
// The page must be cross-origin isolated (Cross-Origin-Opener-Policy:
// same-origin, Cross-Origin-Embedder-Policy: require-corp), and the
// package is best imported in a Web Worker: the async methods run on wasm
// threads, which the main thread of a page may not wait for.
//
//   import { Transformer } from '@hunghg255/napi-zig-image'
//
// The exports are those of index.js, by name and as the default export,
// plus load() for another instance.
import addon, { load } from '@hunghg255/napi-zig-image-wasm32-wasi-threads'

export { load }
export default addon

// What index.js reports for this build, as upstream's browser entry.
export const __napiBindingTarget = 'wasm32-wasi'

export const {
  ResizeFilterType,
  ResizeFit,
  FastResizeFilter,
  JsColorType,
  Orientation,
  BlendMode,
  Gravity,
  CompressionType,
  FilterType,
  ChromaSubsampling,
  PngRowFilter,
  Transformer,
  losslessCompressPng,
  losslessCompressPngSync,
  compressJpeg,
  compressJpegSync,
  pngQuantize,
  pngQuantizeSync,
} = addon
