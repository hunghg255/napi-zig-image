// Loads the binary for the current platform: a local build if there is one
// (`napi-zig build`), otherwise the prebuilt optional dependency - and where
// no native binary fits, the WebAssembly build (through emnapi), local or
// prebuilt.
'use strict'

const { existsSync } = require('node:fs')
const { join } = require('node:path')

const ADDON = 'napi-zig-image'
const PACKAGE = '@hunghg255/napi-zig-image'

// Threaded first: it can do everything the single-threaded build can.
const WASM_IDS = ['wasm32-wasi-threads', 'wasm32-wasi']

function targetIds() {
  const { platform, arch } = process
  if (platform === 'darwin') return [`darwin-${arch}`, 'darwin-universal']
  if (platform !== 'linux') return [`${platform}-${arch}`]
  const report = process.report && process.report.getReport()
  const glibc = report && report.header && report.header.glibcVersionRuntime
  // (32-bit ARM names its float ABI: linux-arm-gnueabihf.)
  if (arch === 'arm') return [`linux-arm-${glibc ? 'gnueabihf' : 'musleabihf'}`]
  return [`linux-${arch}-${glibc ? 'gnu' : 'musl'}`]
}

// What `__napiBindingTarget` reports for each WebAssembly target id (the
// values upstream's loader uses: its threaded build is "wasm32-wasi").
const BINDING_TARGETS = { 'wasm32-wasi-threads': 'wasm32-wasi', 'wasm32-wasi': 'wasm32-wasip1' }

// NAPI_ZIG_IMAGE_FORCE_WASI, or upstream's NAPI_RS_FORCE_WASI (which
// @napi-rs/image reads too): try the WebAssembly build first; "error": only
// the WebAssembly build, failing when there is none instead of falling back
// to the native binary.
const FORCE_WASI = process.env.NAPI_ZIG_IMAGE_FORCE_WASI || process.env.NAPI_RS_FORCE_WASI

function load() {
  const ids = targetIds()
  const errors = []
  const attempt = (local, id) => {
    if (existsSync(local)) return { found: true, exports: require(local) }
    try {
      return { found: true, exports: require(`${PACKAGE}-${id}`) }
    } catch (err) {
      errors.push(err)
      return { found: false }
    }
  }
  const native = () => {
    for (const id of ids) {
      const result = attempt(join(__dirname, `${ADDON}.${id}.node`), id)
      if (result.found) return stamp(result.exports, 'native')
    }
    return null
  }
  // A wasm build's loader sits next to its .wasm (it is the main module of
  // the wasm package).
  const wasm = () => {
    for (const id of WASM_IDS) {
      const result = attempt(join(__dirname, `${ADDON}.${id}.cjs`), id)
      if (result.found) return stamp(result.exports, BINDING_TARGETS[id])
    }
    return null
  }
  const order = !FORCE_WASI || FORCE_WASI === '0' || FORCE_WASI === 'false' ? [native, wasm] : FORCE_WASI === 'error' ? [wasm] : [wasm, native]
  for (const step of order) {
    const exports = step()
    if (exports) return exports
  }
  throw new Error(
    order.length === 1
      ? `${PACKAGE}: no WebAssembly build found, and NAPI_ZIG_IMAGE_FORCE_WASI / NAPI_RS_FORCE_WASI is "error".`
      : `${PACKAGE}: no binary found for ${ids.join(' / ')}, nor a WebAssembly build. ` +
          `Run "napi-zig build", or check that the optional dependency ${PACKAGE}-${ids[0]} ` +
          `(or ${PACKAGE}-${WASM_IDS[0]}) is installed.`,
    { cause: errors[0] },
  )
}

// `__napiBindingTarget`, as upstream's loaders export it: which build was
// loaded. (Set here rather than by the addon: napi-zig turns a leading
// "__" of an export's name into "_", see the README.)
function stamp(exports, target) {
  if (Object.isExtensible(exports) && !Object.prototype.hasOwnProperty.call(exports, '__napiBindingTarget')) {
    Object.defineProperty(exports, '__napiBindingTarget', { configurable: true, enumerable: true, writable: true, value: target })
  }
  return exports
}

module.exports = load()
