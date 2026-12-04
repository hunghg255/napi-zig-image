#!/usr/bin/env node
// `npm run test:wasm`: the node:test suites against the WebAssembly build
// (npm run build:wasm), as upstream's CI runs its tests with
// NAPI_RS_FORCE_WASI=error. NAPI_ZIG_IMAGE_FORCE_WASI=error makes index.js
// load only the wasm build (and fail without it); @napi-rs/image, which the
// tests compare with, stays native. Extra arguments go to `node --test`.
import { spawnSync } from 'node:child_process'

const result = spawnSync(process.execPath, ['--no-warnings', '--test', ...process.argv.slice(2), 'test/*.test.mjs'], {
  stdio: 'inherit',
  env: { ...process.env, NAPI_ZIG_IMAGE_FORCE_WASI: 'error' },
})
process.exit(result.status ?? 1)
