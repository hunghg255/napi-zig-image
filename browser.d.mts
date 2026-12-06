// The declarations of browser.mjs, which TypeScript reads for
// '@hunghg255/napi-zig-image' with a bundler's module resolution ("moduleResolution":
// "bundler") or the "browser" condition; with Node.js's ("node16",
// "nodenext") it reads index.d.mts (index.d.ts for a require).
import * as addon from './index.js'

export * from './index.js'
export { load } from '@hunghg255/napi-zig-image-wasm32-wasi-threads'
export type { LoadOptions } from '@hunghg255/napi-zig-image-wasm32-wasi-threads'
declare const _default: typeof addon
export default _default
