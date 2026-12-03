// A port of upstream's bench/bench.mjs: throughput of a whole pipeline
// (decode, EXIF rotate, resize, encode) with as many tasks in flight as
// there are CPUs, against @napi-rs/image and sharp.
//
//   node bench/bench.mjs            (BENCH_DURATION=ms per library, default 10000)
import { promises as fs } from 'node:fs'
import { cpus } from 'node:os'
import { hrtime } from 'node:process'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

import { from, timer, lastValueFrom, Subject } from 'rxjs'
import { mergeMap, takeUntil } from 'rxjs/operators'
import sharp from 'sharp'

import { Transformer as NapiRsTransformer } from '@napi-rs/image'
import { Transformer, ChromaSubsampling } from '../index.mjs'

const ROOT = join(fileURLToPath(import.meta.url), '..', '..')
// https://github.com/ianare/exif-samples/blob/master/jpg/orientation/portrait_5.jpg
const WITH_EXIF = await fs.readFile(join(ROOT, 'test/fixtures/with-exif.jpg'))
const PNG = await fs.readFile(join(ROOT, 'test/fixtures/un-optimized.png'))

const CPU_LENGTH = cpus().length

const DEFAULT_TOTAL_ITERATIONS = 10000
const DEFAULT_MAX_DURATION = Number(process.env.BENCH_DURATION ?? 10000)

export const results = []

function bench(name, options = {}) {
  const suites = []
  return {
    add(suiteName, suiteFn) {
      suites.push({ name: suiteName, fn: suiteFn })
      return this
    },
    run: async () => {
      let fastest = { perf: -1, name: '' }
      for (const { name: suiteName, fn: suiteFn } of suites) {
        try {
          await suiteFn()
        } catch (e) {
          console.error(`Warming up ${suiteName} failed`)
          throw e
        }
      }
      for (const { name: suiteName, fn: suiteFn } of suites) {
        const iterations = options.iterations ?? DEFAULT_TOTAL_ITERATIONS
        const parallel = options.parallel ?? CPU_LENGTH
        const maxDuration = options.maxDuration ?? DEFAULT_MAX_DURATION
        const start = hrtime.bigint()
        let totalIterations = 0
        let finishedIterations = 0
        const finish$ = new Subject()
        await lastValueFrom(
          from({ length: iterations }).pipe(
            mergeMap(async () => {
              totalIterations++
              await suiteFn()
              finishedIterations++
              if (finishedIterations === totalIterations) {
                finish$.next()
                finish$.complete()
              }
            }, parallel),
            takeUntil(timer(maxDuration)),
          ),
        )
        if (finishedIterations !== totalIterations) {
          await lastValueFrom(finish$)
        }
        const duration = Number(hrtime.bigint() - start)
        const currentPerf = totalIterations / duration
        if (currentPerf > fastest.perf) fastest = { perf: currentPerf, name: suiteName }
        const opsPerSecond = Math.round(currentPerf * 1e9)
        results.push({ suite: name, library: suiteName, opsPerSecond })
        console.info(`${suiteName} ${opsPerSecond} ops/s`)
      }
      console.info(`In ${name} suite, fastest is ${fastest.name}`)
    },
  }
}

await bench('webp')
  .add('napi-zig-image', () => new Transformer(WITH_EXIF).rotate().resize(450 / 2).webp(75))
  .add('@napi-rs/image', () => new NapiRsTransformer(WITH_EXIF).rotate().resize(450 / 2).webp(75))
  .add('sharp', () => sharp(WITH_EXIF).rotate().resize(450 / 2).webp({ quality: 75 }).toBuffer())
  .run()

await bench('jpeg')
  .add('napi-zig-image', () => new Transformer(WITH_EXIF).rotate().resize(450 / 2).jpeg(75))
  .add('@napi-rs/image', () => new NapiRsTransformer(WITH_EXIF).rotate().resize(450 / 2).jpeg(75))
  .add('sharp', () => sharp(WITH_EXIF).rotate().resize(450 / 2).jpeg({ quality: 75 }).toBuffer())
  .run()

await bench('avif')
  .add('napi-zig-image', () =>
    new Transformer(WITH_EXIF).rotate().resize(450 / 2).avif({ quality: 70, chromaSubsampling: ChromaSubsampling.Yuv420 }),
  )
  .add('@napi-rs/image', () =>
    new NapiRsTransformer(WITH_EXIF).rotate().resize(450 / 2).avif({ quality: 70, chromaSubsampling: ChromaSubsampling.Yuv420 }),
  )
  .add('sharp', () => sharp(WITH_EXIF).rotate().resize(450 / 2).avif({ quality: 70, chromaSubsampling: '4:2:0' }).toBuffer())
  .run()

await bench('png (1024x681 RGBA, fastResize to 256)')
  .add('napi-zig-image', () => new Transformer(PNG).fastResize({ width: 256 }).png())
  .add('@napi-rs/image', () => new NapiRsTransformer(PNG).fastResize({ width: 256 }).png())
  .add('sharp', () => sharp(PNG).resize(256).png().toBuffer())
  .run()

if (process.env.BENCH_JSON) await fs.writeFile(process.env.BENCH_JSON, JSON.stringify(results, null, 2))
