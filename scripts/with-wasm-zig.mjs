#!/usr/bin/env node
// Runs a command (`napi-zig build --target wasm32-wasi-threads`, ...) with
// ZIG_LIB_DIR pointing at Zig's own lib directory with one file changed, so
// that the threaded WebAssembly build can link the C library.
//
//   node scripts/with-wasm-zig.mjs napi-zig build --target wasm32-wasi-threads
//
// Why: the C codecs need libc (string and math functions, stdio, setjmp),
// and Zig 0.17.1 cannot build its libc for multi-threaded wasm: its
// lib/c/malloc.zig wraps std.heap.WasmAllocator, which is a compile error
// (`unimplemented`) without `single_threaded`. The copy here (symbolic
// links to every file but that one) gives that malloc a failing allocator
// for multi-threaded wasm instead, which is never called: libc's allocator
// functions are weak symbols, and the addon replaces all of them with
// thread-safe ones (napi-zig's `malloc` / `free`, src/wasm_libc.zig).
// Native targets compile exactly as with the original directory.

import { execFileSync, spawnSync } from 'node:child_process'
import { copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = join(dirname(fileURLToPath(import.meta.url)), '..')
const zig = process.env.NAPI_ZIG_ZIG || 'zig'

function zigEnv() {
  const text = execFileSync(zig, ['env'], { encoding: 'utf8' })
  // ZON from Zig 0.15 (`.lib_dir = "..."`), JSON before.
  const field = (name) => new RegExp(`"?\\.?${name}"?\\s*[:=]\\s*"((?:[^"\\\\]|\\\\.)*)"`).exec(text)?.[1]?.replace(/\\\\/g, '\\')
  return { libDir: field('lib_dir'), version: field('version') }
}

const ORIGINAL = '    .wasm32, .wasm64 => std.heap.WasmAllocator.vtable,'
const PATCHED =
  '    // (napi-zig-image, scripts/with-wasm-zig.mjs: never called, the addon replaces every allocator symbol.)\n' +
  '    .wasm32, .wasm64 => if (builtin.single_threaded) std.heap.WasmAllocator.vtable else std.mem.Allocator.failing.vtable,'

function link(source, target) {
  if (statSync(source).isDirectory()) symlinkSync(source, target, process.platform === 'win32' ? 'junction' : 'dir')
  else if (process.platform === 'win32') copyFileSync(source, target)
  else symlinkSync(source, target, 'file')
}

export function wasmZigLib() {
  const { libDir, version } = zigEnv()
  if (!libDir) throw new Error(`could not find Zig's lib directory in \`${zig} env\``)
  const malloc = readFileSync(join(libDir, 'c', 'malloc.zig'), 'utf8')
  if (!malloc.includes(ORIGINAL)) {
    // A Zig whose libc builds for threaded wasm (or one this script does not know).
    if (!malloc.includes('WasmAllocator')) return libDir
    throw new Error(`${join(libDir, 'c', 'malloc.zig')} is not the one scripts/with-wasm-zig.mjs knows (Zig ${version}): update the script`)
  }
  const dir = join(root, '.zig-cache', 'wasm-zig-lib', version)
  const stamp = join(dir, '.source')
  if (existsSync(stamp) && readFileSync(stamp, 'utf8') === libDir) return dir
  rmSync(dir, { recursive: true, force: true })
  mkdirSync(join(dir, 'c'), { recursive: true })
  for (const name of readdirSync(libDir)) if (name !== 'c') link(join(libDir, name), join(dir, name))
  for (const name of readdirSync(join(libDir, 'c'))) {
    if (name !== 'malloc.zig') link(join(libDir, 'c', name), join(dir, 'c', name))
  }
  writeFileSync(join(dir, 'c', 'malloc.zig'), malloc.replace(ORIGINAL, PATCHED))
  writeFileSync(stamp, libDir)
  return dir
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const [command, ...args] = process.argv.slice(2)
  const dir = wasmZigLib()
  if (!command) {
    console.log(dir)
    process.exit(0)
  }
  const result = spawnSync(command, args, {
    stdio: 'inherit',
    env: { ...process.env, ZIG_LIB_DIR: dir },
    shell: process.platform === 'win32',
  })
  if (result.error) throw result.error
  process.exit(result.status ?? 1)
}
