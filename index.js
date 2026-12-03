// Loads the binary for the current platform: a local build if there is one
// (`napi-zig build`), otherwise the prebuilt optional dependency - and where
// no native binary fits, the WebAssembly build (through emnapi), local or
// prebuilt.
'use strict'

const { existsSync } = require('node:fs')
const { join } = require('node:path')

const ADDON = 'napi-zig-image'
const PACKAGE = 'napi-zig-image'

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
  for (const id of ids) {
    const result = attempt(join(__dirname, `${ADDON}.${id}.node`), id)
    if (result.found) return result.exports
  }
  // A wasm build's loader sits next to its .wasm (it is the main module of
  // the wasm package).
  for (const id of WASM_IDS) {
    const result = attempt(join(__dirname, `${ADDON}.${id}.cjs`), id)
    if (result.found) return result.exports
  }
  throw new Error(
    `${PACKAGE}: no binary found for ${ids.join(' / ')}, nor a WebAssembly build. ` +
      `Run "napi-zig build", or check that the optional dependency ${PACKAGE}-${ids[0]} ` +
      `(or ${PACKAGE}-${WASM_IDS[1]}) is installed.`,
    { cause: errors[0] },
  )
}

module.exports = load()
