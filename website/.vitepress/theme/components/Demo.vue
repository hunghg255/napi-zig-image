<script setup lang="ts">
// The live demo: napi-zig-image's WebAssembly build in a module worker of
// this page. GitHub Pages sends no COOP / COEP headers, so the page first
// installs coi-serviceworker (public/coi-serviceworker.js), which adds them,
// and reloads once; then the worker loads the build (public/wasm/, copied
// by scripts/sync-wasm.mjs) and runs each job on the build's thread pool.
import { computed, onBeforeUnmount, onMounted, reactive, ref, shallowRef, watch } from 'vue'
import { useData, withBase } from 'vitepress'
import type { ImageInfo, Op, OpType, OutputFormat, OutputSpec, WorkerResponse } from '../demo/types'
import { CHROMA, COMPRESSION, FAST_FILTERS, FITS, ORIENTATIONS, PNG_FILTERS, RESIZE_FILTERS, generate } from '../demo/codegen'

const { lang } = useData()
const vi = computed(() => lang.value.startsWith('vi'))

// --- strings -------------------------------------------------------------------
const EN = {
  isolating: 'Making this page cross-origin isolated. GitHub Pages cannot send the COOP / COEP headers the threaded build needs, so a small service worker adds them; the page reloads once.',
  isolateFailed: 'This page could not be made cross-origin isolated, so SharedArrayBuffer is not available and the threaded WebAssembly build cannot start. Service workers may be blocked here (a private window, or a browser setting). Try a normal window of a current Chrome, Edge, Firefox or Safari.',
  loading: 'Loading the WebAssembly build',
  fatal: 'The WebAssembly build failed to load.',
  missing: 'This copy of the site was built without the WebAssembly build (npm run build:wasm, then build the site again).',
  ready: (target: string, size: string, s: string) => `${target} build, ${size}, ready in ${s}. Cross-origin isolated; jobs run on a pool of wasm threads, off the main thread.`,
  source: 'Image',
  choose: 'Choose a file',
  dropHint: 'Drop an image anywhere on the preview, paste one, or pick a sample.',
  samples: 'Samples',
  svgBackground: 'SVG background',
  svgBackgroundHint: 'Any CSS colour; empty for transparent. Text is not drawn in WebAssembly (no fonts).',
  pipeline: 'Operations',
  pipelineHint: 'Tick the ones to apply. Whatever order they are called in, a Transformer applies each once, in this order (as @napi-rs/image does): crop comes after resize.',
  noOps: 'No operations: the image is only re-encoded.',
  output: 'Output',
  groups: { common: 'Encode', optimize: 'Optimize', other: 'Other formats' },
  quality: 'Quality',
  speed: 'Speed',
  chroma: 'Chroma subsampling',
  compression: 'Compression',
  pngFilter: 'Row filter',
  strip: 'Strip metadata chunks',
  minQuality: 'Min quality',
  maxQuality: 'Max quality',
  colors: 'Colours (0 = automatic)',
  lossless: '100 is a lossless transcode',
  before: 'Before',
  after: 'After',
  slider: 'Slider',
  side: 'Side by side',
  compare: 'Compare position',
  running: 'Encoding',
  time: 'Time in wasm',
  download: 'Download',
  code: 'The same in code',
  copy: 'Copy',
  copied: 'Copied',
  noPreview: 'Browsers cannot display this format; download it to look at it.',
  browserDecoded: (f: string) => `napi-zig-image does not read ${f.toUpperCase()} (neither does @napi-rs/image): the browser decoded it, and the pixels went in through Transformer.fromRgbaPixels().`,
  width: 'Width',
  height: 'Height',
  auto: 'auto',
  filter: 'Filter',
  fit: 'Fit',
  orientation: 'Orientation',
  sigma: 'Sigma',
  threshold: 'Threshold',
  value: 'Amount',
  degrees: 'Degrees',
  factor: 'Factor',
  smaller: 'smaller',
  larger: 'larger',
  failed: 'Failed',
}
const VI: typeof EN = {
  isolating: 'Đang bật cross-origin isolation cho trang. GitHub Pages không gửi được header COOP / COEP mà bản build đa luồng cần, nên một service worker nhỏ sẽ thêm chúng; trang tải lại một lần.',
  isolateFailed: 'Không bật được cross-origin isolation cho trang này, nên không có SharedArrayBuffer và bản WebAssembly đa luồng không chạy được. Có thể service worker bị chặn (cửa sổ ẩn danh hoặc cài đặt trình duyệt). Hãy thử cửa sổ thường của Chrome, Edge, Firefox hoặc Safari bản mới.',
  loading: 'Đang tải bản build WebAssembly',
  fatal: 'Không tải được bản build WebAssembly.',
  missing: 'Bản site này được build mà không có bản WebAssembly (chạy npm run build:wasm rồi build lại site).',
  ready: (target: string, size: string, s: string) => `Bản ${target}, ${size}, sẵn sàng sau ${s}. Trang đã cross-origin isolated; mọi tác vụ chạy trên nhóm luồng wasm, ngoài luồng chính.`,
  source: 'Ảnh',
  choose: 'Chọn file',
  dropHint: 'Thả ảnh vào khung xem trước, dán ảnh, hoặc chọn một ảnh mẫu.',
  samples: 'Ảnh mẫu',
  svgBackground: 'Nền SVG',
  svgBackgroundHint: 'Màu CSS bất kỳ; để trống là trong suốt. WebAssembly không vẽ chữ (không có font).',
  pipeline: 'Các phép xử lý',
  pipelineHint: 'Đánh dấu các phép cần áp dụng. Dù gọi theo thứ tự nào, Transformer áp dụng mỗi phép một lần, theo thứ tự này (như @napi-rs/image): crop chạy sau resize.',
  noOps: 'Không có phép xử lý: ảnh chỉ được mã hoá lại.',
  output: 'Đầu ra',
  groups: { common: 'Mã hoá', optimize: 'Tối ưu', other: 'Định dạng khác' },
  quality: 'Chất lượng',
  speed: 'Tốc độ',
  chroma: 'Chroma subsampling',
  compression: 'Mức nén',
  pngFilter: 'Bộ lọc hàng',
  strip: 'Bỏ các chunk metadata',
  minQuality: 'Chất lượng tối thiểu',
  maxQuality: 'Chất lượng tối đa',
  colors: 'Số màu (0 = tự động)',
  lossless: '100 là chuyển mã lossless',
  before: 'Trước',
  after: 'Sau',
  slider: 'Thanh trượt',
  side: 'Cạnh nhau',
  compare: 'Vị trí so sánh',
  running: 'Đang mã hoá',
  time: 'Thời gian trong wasm',
  download: 'Tải về',
  code: 'Đoạn code tương ứng',
  copy: 'Sao chép',
  copied: 'Đã chép',
  noPreview: 'Trình duyệt không hiển thị được định dạng này; hãy tải về để xem.',
  browserDecoded: (f: string) => `napi-zig-image không đọc ${f.toUpperCase()} (@napi-rs/image cũng vậy): trình duyệt đã giải mã, rồi điểm ảnh được đưa vào qua Transformer.fromRgbaPixels().`,
  width: 'Rộng',
  height: 'Cao',
  auto: 'tự động',
  filter: 'Bộ lọc',
  fit: 'Kiểu khớp',
  orientation: 'Hướng',
  sigma: 'Sigma',
  threshold: 'Ngưỡng',
  value: 'Mức',
  degrees: 'Độ',
  factor: 'Hệ số',
  smaller: 'nhỏ hơn',
  larger: 'lớn hơn',
  failed: 'Lỗi',
}
const t = computed(() => (vi.value ? VI : EN))

// --- samples, formats ------------------------------------------------------------
const SAMPLES = [
  { file: 'fox.jpg', label: 'Fox, JPEG', labelVi: 'Cáo, JPEG' },
  { file: 'fox.png', label: 'Fox, PNG 1.2 MB', labelVi: 'Cáo, PNG 1,2 MB' },
  { file: 'with-exif.jpg', label: 'EXIF-rotated JPEG', labelVi: 'JPEG xoay theo EXIF' },
  { file: 'colorchecker.svg', label: 'SVG card', labelVi: 'Thẻ SVG' },
  { file: 'debian.svg', label: 'SVG logo', labelVi: 'Logo SVG' },
  { file: 'rgb8-lzw.tiff', label: 'TIFF, LZW', labelVi: 'TIFF, LZW' },
  { file: 'rgb.hdr', label: 'Radiance HDR', labelVi: 'Radiance HDR' },
]

const FORMAT_GROUPS: { key: keyof typeof EN.groups; items: { value: OutputFormat; label: string }[] }[] = [
  {
    key: 'common',
    items: [
      { value: 'webp', label: 'WebP' },
      { value: 'webpLossless', label: 'WebP lossless' },
      { value: 'avif', label: 'AVIF' },
      { value: 'jpeg', label: 'JPEG' },
      { value: 'png', label: 'PNG' },
    ],
  },
  {
    key: 'optimize',
    items: [
      { value: 'losslessCompressPng', label: 'losslessCompressPng' },
      { value: 'pngQuantize', label: 'pngQuantize' },
      { value: 'compressJpeg', label: 'compressJpeg' },
    ],
  },
  {
    key: 'other',
    items: [
      { value: 'bmp', label: 'BMP' },
      { value: 'tiff', label: 'TIFF' },
      { value: 'ico', label: 'ICO' },
      { value: 'pnm', label: 'PNM' },
      { value: 'tga', label: 'TGA' },
    ],
  },
]

const OUT_TYPE: Record<OutputFormat, { mime: string; ext: string }> = {
  webp: { mime: 'image/webp', ext: 'webp' },
  webpLossless: { mime: 'image/webp', ext: 'webp' },
  avif: { mime: 'image/avif', ext: 'avif' },
  jpeg: { mime: 'image/jpeg', ext: 'jpg' },
  png: { mime: 'image/png', ext: 'png' },
  losslessCompressPng: { mime: 'image/png', ext: 'png' },
  pngQuantize: { mime: 'image/png', ext: 'png' },
  compressJpeg: { mime: 'image/jpeg', ext: 'jpg' },
  bmp: { mime: 'image/bmp', ext: 'bmp' },
  tiff: { mime: 'image/tiff', ext: 'tiff' },
  ico: { mime: 'image/x-icon', ext: 'ico' },
  pnm: { mime: 'image/x-portable-anymap', ext: 'pam' },
  tga: { mime: 'image/x-tga', ext: 'tga' },
}
const SHOWABLE = new Set(['image/webp', 'image/avif', 'image/jpeg', 'image/png', 'image/bmp', 'image/x-icon'])

const OP_TYPES: OpType[] = ['rotate', 'resize', 'fastResize', 'grayscale', 'invert', 'adjustContrast', 'blur', 'unsharpen', 'brighten', 'huerotate', 'opacity', 'crop']

// --- state -------------------------------------------------------------------------
type Phase = 'isolating' | 'loading' | 'ready' | 'fatal'
const phase = ref<Phase>('loading')
const fatal = ref('')
const runtime = ref<{ target: string; ms: number; wasmBytes: number; gz: number } | null>(null)

interface Source {
  name: string
  bytes: ArrayBuffer
  size: number
  isSvg: boolean
  url: string
  info: ImageInfo | null
}
const source = shallowRef<Source | null>(null)
const svgBackground = ref('')
const sourceError = ref('')

// One of each operation, in the order the library applies them
// (src/pipeline.zig, upstream's apply_transforms).
const enabled = reactive<Record<OpType, boolean>>(Object.fromEntries(OP_TYPES.map((type) => [type, false])) as Record<OpType, boolean>)
const params = reactive<Record<OpType, Op>>(Object.fromEntries(OP_TYPES.map((type) => [type, defaults(type, null)])) as Record<OpType, Op>)
const ops = computed<Op[]>(() => OP_TYPES.filter((type) => enabled[type]).map((type) => params[type]))

const output = reactive<OutputSpec>({
  format: 'webp',
  quality: 80,
  speed: 8,
  chromaSubsampling: 2,
  compressionType: 0,
  filterType: 0,
  strip: true,
  minQuality: 70,
  maxQuality: 95,
  colors: 0,
})

interface Result {
  url: string | null
  size: number
  ms: number
  info: ImageInfo
  mime: string
  name: string
}
const result = shallowRef<Result | null>(null)
const runError = ref('')
const running = ref(false)
const elapsed = ref(0)
const view = ref<'slider' | 'side'>('slider')
const split = ref(50)
const dragging = ref(false)
const codeCopied = ref(false)

let worker: Worker | null = null
let jobId = 0
let currentJob = 0
let pending = false
let rafId = 0
const inspections = new Map<number, (r: WorkerResponse) => void>()

// --- isolation and loading ------------------------------------------------------------
function isolate() {
  phase.value = 'isolating'
  // A loop guard: if the reload did not make the page isolated, stop.
  const key = 'nzi-coi-attempt'
  let attempts = 0
  try {
    attempts = Number(sessionStorage.getItem(key) || 0)
    sessionStorage.setItem(key, String(attempts + 1))
  } catch {}
  if (attempts >= 2 || !('serviceWorker' in navigator) || !window.isSecureContext) {
    phase.value = 'fatal'
    fatal.value = t.value.isolateFailed
    return
  }
  const script = document.createElement('script')
  script.src = withBase('/coi-serviceworker.js')
  document.head.appendChild(script)
  setTimeout(() => {
    if (phase.value === 'isolating') {
      phase.value = 'fatal'
      fatal.value = t.value.isolateFailed
    }
  }, 15000)
}

async function start() {
  try {
    sessionStorage.removeItem('nzi-coi-attempt')
  } catch {}
  phase.value = 'loading'
  let manifest: { entry: string; wasmBytes: number; wasmGzipBytes: number }
  try {
    const response = await fetch(withBase('/wasm/manifest.json'), { cache: 'no-store' })
    if (!response.ok) throw new Error(`HTTP ${response.status}`)
    manifest = await response.json()
  } catch {
    phase.value = 'fatal'
    fatal.value = t.value.missing
    return
  }
  worker = new Worker(new URL('../demo/worker.ts', import.meta.url), { type: 'module', name: 'napi-zig-image demo' })
  worker.onmessage = (event: MessageEvent<WorkerResponse>) => onMessage(event.data, manifest)
  worker.onerror = (event) => {
    phase.value = 'fatal'
    fatal.value = `${t.value.fatal} ${event.message ?? ''}`
  }
  worker.postMessage({ type: 'init', entry: new URL(withBase(`/wasm/${manifest.entry}`), location.href).href })
}

function onMessage(msg: WorkerResponse, manifest: { wasmBytes: number; wasmGzipBytes: number }) {
  switch (msg.type) {
    case 'ready':
      runtime.value = { target: msg.target, ms: msg.ms, wasmBytes: manifest.wasmBytes, gz: manifest.wasmGzipBytes }
      phase.value = 'ready'
      loadSample(SAMPLES[0].file)
      break
    case 'fatal':
      phase.value = 'fatal'
      fatal.value = `${t.value.fatal} ${msg.error}`
      break
    case 'inspected':
    case 'error':
    case 'result': {
      const waiter = inspections.get(msg.id)
      if (waiter) {
        inspections.delete(msg.id)
        waiter(msg)
      } else if (msg.id === currentJob) finishJob(msg)
      break
    }
  }
}

onMounted(() => {
  if (!window.crossOriginIsolated) isolate()
  else start()
  window.addEventListener('paste', onPaste)
})

onBeforeUnmount(() => {
  worker?.terminate()
  cancelAnimationFrame(rafId)
  window.removeEventListener('paste', onPaste)
  if (source.value) URL.revokeObjectURL(source.value.url)
  if (result.value?.url) URL.revokeObjectURL(result.value.url)
})

// --- sources -------------------------------------------------------------------------
const looksLikeSvg = (name: string, bytes: Uint8Array) => {
  if (/\.svgz?$/i.test(name)) return true
  const head = new TextDecoder().decode(bytes.subarray(0, 256)).trimStart()
  return head.startsWith('<svg') || (head.startsWith('<?xml') && head.includes('<svg'))
}

async function setSource(name: string, buffer: ArrayBuffer) {
  if (!worker) return
  sourceError.value = ''
  const bytes = new Uint8Array(buffer)
  const isSvg = looksLikeSvg(name, bytes)
  const id = ++jobId
  const reply = await new Promise<WorkerResponse>((resolve) => {
    inspections.set(id, resolve)
    worker!.postMessage({ type: 'inspect', id, input: buffer.slice(0), isSvg, svgBackground: svgBackground.value })
  })
  if (reply.type !== 'inspected') {
    sourceError.value = reply.type === 'error' ? reply.error : 'unexpected reply'
    return
  }
  const info = reply.info
  const shown = isSvg
    ? new Blob([bytes], { type: 'image/svg+xml' })
    : info.preview
      ? new Blob([info.preview], { type: 'image/webp' })
      : new Blob([bytes])
  if (source.value) URL.revokeObjectURL(source.value.url)
  source.value = { name, bytes: buffer, size: buffer.byteLength, isSvg, url: URL.createObjectURL(shown), info }
  // Until the operations are edited, they are the defaults for each image.
  if (!touchedOps) {
    for (const type of OP_TYPES) {
      enabled[type] = !isSvg && (type === 'rotate' || type === 'resize')
      params[type] = defaults(type, info)
    }
  }
  schedule()
}

let touchedOps = false
const markTouched = () => (touchedOps = true)

async function loadSample(file: string) {
  try {
    const response = await fetch(withBase(`/samples/${file}`))
    if (!response.ok) throw new Error(`HTTP ${response.status}`)
    await setSource(file, await response.arrayBuffer())
  } catch (err) {
    sourceError.value = String((err as Error)?.message ?? err)
  }
}

async function onFile(event: Event) {
  const file = (event.target as HTMLInputElement).files?.[0]
  if (file) await setSource(file.name, await file.arrayBuffer())
  ;(event.target as HTMLInputElement).value = ''
}

async function onDrop(event: DragEvent) {
  dragging.value = false
  const file = event.dataTransfer?.files?.[0]
  if (file) await setSource(file.name, await file.arrayBuffer())
}

async function onPaste(event: ClipboardEvent) {
  const file = [...(event.clipboardData?.files ?? [])].find((f) => f.type.startsWith('image/'))
  if (file && phase.value === 'ready') await setSource(file.name || 'pasted.png', await file.arrayBuffer())
}

// --- operations ---------------------------------------------------------------------------
function defaults(type: OpType, info: ImageInfo | null = source.value?.info ?? null): Op {
  const w = info?.width || 1024
  const h = info?.height || 768
  switch (type) {
    case 'rotate':
      return { type, orientation: 0 }
    case 'resize':
      return { type, width: Math.min(800, w), height: null, filter: 4, fit: 0 }
    case 'fastResize':
      return { type, width: Math.min(800, w), height: null, filter: 5, fit: 0 }
    case 'crop': {
      // crop() runs after resize(): centre it in the resized image.
      const r = enabled.resize && params.resize?.type === 'resize' && params.resize.width < w ? params.resize.width / w : 1
      const cw = Math.round(w * r)
      const ch = Math.round(h * r)
      const size = Math.round(Math.min(cw, ch) * 0.6)
      return { type, x: Math.round((cw - size) / 2), y: Math.round((ch - size) / 2), width: size, height: size }
    }
    case 'blur':
      return { type, sigma: 2 }
    case 'unsharpen':
      return { type, sigma: 2, threshold: 5 }
    case 'grayscale':
    case 'invert':
      return { type }
    case 'adjustContrast':
      return { type, value: 20 }
    case 'brighten':
      return { type, value: 20 }
    case 'huerotate':
      return { type, value: 90 }
    case 'opacity':
      return { type, value: 0.6 }
  }
}

// A crop switched on starts centred in the image it will cut (after resize).
watch(
  () => enabled.crop,
  (on) => {
    if (on) params.crop = defaults('crop')
  },
)

// --- running ---------------------------------------------------------------------------------
let timer: ReturnType<typeof setTimeout> | undefined
function schedule() {
  clearTimeout(timer)
  timer = setTimeout(run, 220)
}

function plainOps(): Op[] {
  return ops.value.map((op) => ({ ...op }))
}

function run() {
  if (!worker || !source.value || phase.value !== 'ready') return
  if (running.value) {
    pending = true
    return
  }
  pending = false
  running.value = true
  runError.value = ''
  const started = performance.now()
  const tick = () => {
    elapsed.value = performance.now() - started
    rafId = requestAnimationFrame(tick)
  }
  tick()
  const id = ++jobId
  currentJob = id
  const src = source.value
  worker.postMessage({
    type: 'run',
    job: { id, input: src.bytes.slice(0), isSvg: src.isSvg, svgBackground: svgBackground.value, ops: plainOps(), output: { ...output } },
  })
}

function finishJob(msg: WorkerResponse) {
  cancelAnimationFrame(rafId)
  running.value = false
  if (msg.type === 'result') {
    const type = OUT_TYPE[output.format]
    const shown = msg.info.preview
      ? new Blob([msg.info.preview], { type: 'image/webp' })
      : SHOWABLE.has(type.mime)
        ? new Blob([msg.output], { type: type.mime })
        : null
    if (result.value?.url) URL.revokeObjectURL(result.value.url)
    if (downloadUrl.value) URL.revokeObjectURL(downloadUrl.value)
    downloadUrl.value = URL.createObjectURL(new Blob([msg.output], { type: type.mime }))
    const base = (source.value?.name ?? 'image').replace(/\.[^.]+$/, '')
    result.value = {
      url: shown ? URL.createObjectURL(shown) : null,
      size: msg.output.byteLength,
      ms: msg.ms,
      info: msg.info,
      mime: type.mime,
      name: `${base}-napi-zig-image.${type.ext}`,
    }
  } else if (msg.type === 'error') {
    runError.value = msg.error
  }
  if (pending) run()
}
const downloadUrl = ref<string | null>(null)

watch([() => JSON.stringify(ops.value), () => ({ ...output }), svgBackground], schedule, { deep: true })
watch(svgBackground, () => {
  if (source.value?.isSvg) setSource(source.value.name, source.value.bytes)
})

// --- display ------------------------------------------------------------------------------------
const nf = computed(() => new Intl.NumberFormat(vi.value ? 'vi-VN' : 'en-US', { maximumFractionDigits: 1 }))
// Decimal units, as the README and the benchmarks give sizes.
function bytes(n: number) {
  if (n < 1000) return `${n} B`
  if (n < 1e6) return `${nf.value.format(n / 1000)} kB`
  return `${nf.value.format(n / 1e6)} MB`
}
function ms(n: number) {
  return n < 1000 ? `${Math.round(n)} ms` : `${nf.value.format(n / 1000)} s`
}

const runtimeLine = computed(() => {
  const r = runtime.value
  if (!r) return ''
  const size = vi.value
    ? `${bytes(r.wasmBytes)} (gzip ${bytes(r.gz)})`
    : `${bytes(r.wasmBytes)} (${bytes(r.gz)} gzipped)`
  return t.value.ready(r.target, size, ms(r.ms))
})

const delta = computed(() => {
  if (!result.value || !source.value) return null
  const d = result.value.size / source.value.size - 1
  const pct = nf.value.format(Math.abs(d) * 100)
  return { smaller: d <= 0, text: `${d <= 0 ? '−' : '+'}${pct}% ${d <= 0 ? t.value.smaller : t.value.larger}` }
})

const aspect = computed(() => {
  const info = result.value?.info.width ? result.value.info : source.value?.info
  return info && info.width ? `${info.width} / ${info.height}` : '3 / 2'
})

const code = computed(() =>
  generate(plainOps(), output, source.value?.isSvg ?? false, svgBackground.value, source.value?.info?.decodedBy === 'browser', source.value?.info?.format ?? ''),
)
async function copyCode() {
  try {
    await navigator.clipboard.writeText(code.value)
    codeCopied.value = true
    setTimeout(() => (codeCopied.value = false), 1500)
  } catch {}
}

const sourceLabel = (s: (typeof SAMPLES)[number]) => (vi.value ? s.labelVi : s.label)
const fmtName = (f: string) => (f === 'jpeg' ? 'JPEG' : f === 'webp' ? 'WebP' : f.toUpperCase())
</script>

<template>
  <div class="demo" :class="{ busy: running }">
    <p class="status" :class="phase" role="status" aria-live="polite">
      <template v-if="phase === 'isolating'">{{ t.isolating }}</template>
      <template v-else-if="phase === 'loading'">{{ t.loading }}<span class="dots" aria-hidden="true" /></template>
      <template v-else-if="phase === 'fatal'">{{ fatal }}</template>
      <template v-else>{{ runtimeLine }}</template>
    </p>

    <div class="layout">
      <div class="aside">
        <section class="panel p-source" :aria-label="t.source">
          <h2>{{ t.source }}</h2>
          <p class="hint">{{ t.dropHint }}</p>
          <label class="file" :class="{ disabled: phase !== 'ready' }">
            <input type="file" :disabled="phase !== 'ready'" accept="image/*,.svg,.svgz,.tif,.tiff,.jxl,.avif,.heic,.pnm,.ppm,.pgm,.pbm,.pam,.dds,.hdr,.ico,.bmp" @change="onFile" />
            {{ t.choose }}
          </label>
          <div class="samples" role="group" :aria-label="t.samples">
            <button
              v-for="s in SAMPLES"
              :key="s.file"
              type="button"
              class="chip"
              :aria-pressed="source?.name === s.file"
              :disabled="phase !== 'ready'"
              @click="loadSample(s.file)"
            >
              {{ sourceLabel(s) }}
            </button>
          </div>
          <label v-if="source?.isSvg" class="field">
            <span>{{ t.svgBackground }}</span>
            <input v-model.lazy="svgBackground" type="text" placeholder="#ffffff" spellcheck="false" />
            <small>{{ t.svgBackgroundHint }}</small>
          </label>
          <p v-if="source?.info?.decodedBy === 'browser'" class="note">{{ t.browserDecoded(source.info.format) }}</p>
          <p v-if="sourceError" class="error">{{ sourceError }}</p>
        </section>

        <section class="panel p-pipeline" :aria-label="t.pipeline" @input="markTouched" @change="markTouched">
          <h2>{{ t.pipeline }}</h2>
          <p class="hint">{{ t.pipelineHint }}</p>
          <ol class="ops">
            <li v-for="type in OP_TYPES" :key="type" class="op" :class="{ on: enabled[type] }">
              <label class="op-head">
                <input v-model="enabled[type]" type="checkbox" />
                <code>.{{ type }}()</code>
              </label>
              <template v-if="enabled[type]">
                <div v-if="params[type].type === 'rotate'" class="op-body">
                  <label class="field"><span>{{ t.orientation }}</span>
                    <select v-model.number="params[type].orientation">
                      <option v-for="(name, n) in ORIENTATIONS" :key="n" :value="n">{{ n === 0 ? 'EXIF (rotate())' : name }}</option>
                    </select>
                  </label>
                </div>
                <div v-else-if="params[type].type === 'resize' || params[type].type === 'fastResize'" class="op-body grid2">
                  <label class="field"><span>{{ t.width }}</span><input v-model.number.lazy="params[type].width" type="number" min="1" max="8192" /></label>
                  <label class="field"><span>{{ t.height }}</span><input v-model.number.lazy="params[type].height" type="number" min="1" max="8192" :placeholder="t.auto" /></label>
                  <label class="field"><span>{{ t.filter }}</span>
                    <select v-model.number="params[type].filter">
                      <option v-for="(name, n) in type === 'resize' ? RESIZE_FILTERS : FAST_FILTERS" :key="name" :value="n">{{ name }}</option>
                    </select>
                  </label>
                  <label class="field"><span>{{ t.fit }}</span>
                    <select v-model.number="params[type].fit" :disabled="!params[type].height">
                      <option v-for="(name, n) in FITS" :key="name" :value="n">{{ name }}</option>
                    </select>
                  </label>
                </div>
                <div v-else-if="params[type].type === 'crop'" class="op-body grid2">
                  <label class="field"><span>x</span><input v-model.number.lazy="params[type].x" type="number" min="0" /></label>
                  <label class="field"><span>y</span><input v-model.number.lazy="params[type].y" type="number" min="0" /></label>
                  <label class="field"><span>{{ t.width }}</span><input v-model.number.lazy="params[type].width" type="number" min="1" /></label>
                  <label class="field"><span>{{ t.height }}</span><input v-model.number.lazy="params[type].height" type="number" min="1" /></label>
                </div>
                <div v-else-if="params[type].type === 'blur'" class="op-body">
                  <label class="field range"><span>{{ t.sigma }} <output>{{ params[type].sigma }}</output></span><input v-model.number="params[type].sigma" type="range" min="0.5" max="20" step="0.5" /></label>
                </div>
                <div v-else-if="params[type].type === 'unsharpen'" class="op-body">
                  <label class="field range"><span>{{ t.sigma }} <output>{{ params[type].sigma }}</output></span><input v-model.number="params[type].sigma" type="range" min="0.5" max="10" step="0.5" /></label>
                  <label class="field range"><span>{{ t.threshold }} <output>{{ params[type].threshold }}</output></span><input v-model.number="params[type].threshold" type="range" min="0" max="50" step="1" /></label>
                </div>
                <div v-else-if="params[type].type === 'adjustContrast' || params[type].type === 'brighten'" class="op-body">
                  <label class="field range"><span>{{ t.value }} <output>{{ params[type].value }}</output></span><input v-model.number="params[type].value" type="range" min="-100" max="100" step="1" /></label>
                </div>
                <div v-else-if="params[type].type === 'huerotate'" class="op-body">
                  <label class="field range"><span>{{ t.degrees }} <output>{{ params[type].value }}</output></span><input v-model.number="params[type].value" type="range" min="0" max="360" step="5" /></label>
                </div>
                <div v-else-if="params[type].type === 'opacity'" class="op-body">
                  <label class="field range"><span>{{ t.factor }} <output>{{ params[type].value }}</output></span><input v-model.number="params[type].value" type="range" min="0" max="1" step="0.05" /></label>
                </div>
              </template>
            </li>
          </ol>
          <p v-if="!ops.length" class="hint after-ops">{{ t.noOps }}</p>
        </section>

        <section class="panel p-output" :aria-label="t.output">
          <h2>{{ t.output }}</h2>
          <fieldset v-for="group in FORMAT_GROUPS" :key="group.key" class="formats">
            <legend>{{ t.groups[group.key] }}</legend>
            <label v-for="item in group.items" :key="item.value" class="seg" :class="{ mono: group.key === 'optimize' }">
              <input v-model="output.format" type="radio" name="nzi-format" :value="item.value" />
              <span>{{ item.label }}</span>
            </label>
          </fieldset>
          <div class="opts">
            <label v-if="['webp', 'jpeg', 'avif', 'compressJpeg'].includes(output.format)" class="field range">
              <span>{{ t.quality }} <output>{{ output.quality }}</output></span>
              <input v-model.number="output.quality" type="range" min="1" max="100" step="1" />
              <small v-if="output.format === 'compressJpeg'">{{ t.lossless }}</small>
            </label>
            <template v-if="output.format === 'avif'">
              <label class="field range"><span>{{ t.speed }} <output>{{ output.speed }}</output></span><input v-model.number="output.speed" type="range" min="1" max="10" step="1" /></label>
              <label class="field"><span>{{ t.chroma }}</span>
                <select v-model.number="output.chromaSubsampling">
                  <option v-for="(name, n) in CHROMA" :key="name" :value="n">{{ name }}</option>
                </select>
              </label>
            </template>
            <div v-if="output.format === 'png'" class="grid2">
              <label class="field"><span>{{ t.compression }}</span>
                <select v-model.number="output.compressionType">
                  <option v-for="(name, n) in COMPRESSION" :key="name" :value="n">{{ name }}</option>
                </select>
              </label>
              <label class="field"><span>{{ t.pngFilter }}</span>
                <select v-model.number="output.filterType">
                  <option v-for="(name, n) in PNG_FILTERS" :key="name" :value="n">{{ name }}</option>
                </select>
              </label>
            </div>
            <label v-if="output.format === 'losslessCompressPng'" class="check">
              <input v-model="output.strip" type="checkbox" /> {{ t.strip }}
            </label>
            <template v-if="output.format === 'pngQuantize'">
              <label class="field range"><span>{{ t.minQuality }} <output>{{ output.minQuality }}</output></span><input v-model.number="output.minQuality" type="range" min="0" max="100" step="1" /></label>
              <label class="field range"><span>{{ t.maxQuality }} <output>{{ output.maxQuality }}</output></span><input v-model.number="output.maxQuality" type="range" min="0" max="100" step="1" /></label>
              <label class="field range"><span>{{ t.speed }} <output>{{ output.speed }}</output></span><input v-model.number="output.speed" type="range" min="1" max="10" step="1" /></label>
              <label class="field range"><span>{{ t.colors }} <output>{{ output.colors }}</output></span><input v-model.number="output.colors" type="range" min="0" max="256" step="2" /></label>
            </template>
          </div>
        </section>
      </div>

      <div class="main">
        <section
          class="viewer"
          :class="[view, { dragging }]"
          @dragover.prevent="dragging = true"
          @dragleave="dragging = false"
          @drop.prevent="onDrop"
        >
          <div class="viewer-bar">
            <div class="toggle" role="group">
              <button type="button" :aria-pressed="view === 'slider'" @click="view = 'slider'">{{ t.slider }}</button>
              <button type="button" :aria-pressed="view === 'side'" @click="view = 'side'">{{ t.side }}</button>
            </div>
            <span v-if="running" class="running">{{ t.running }} {{ ms(elapsed) }}</span>
          </div>
          <div class="progress" :class="{ on: running }" aria-hidden="true" />

          <div v-if="view === 'slider'" class="stage nzi-checker" :style="{ aspectRatio: aspect }">
            <img v-if="source" class="img before" :src="source.url" alt="" />
            <img
              v-if="result?.url"
              class="img after"
              :src="result.url"
              :alt="t.after"
              :style="{ clipPath: `inset(0 0 0 ${split}%)` }"
            />
            <p v-else-if="result && !result.url" class="no-preview">{{ t.noPreview }}</p>
            <div v-if="result?.url" class="divider" :style="{ left: `${split}%` }" aria-hidden="true"><span /></div>
            <span class="tag left">{{ t.before }}</span>
            <span class="tag right">{{ t.after }}</span>
            <input v-if="result?.url" v-model.number="split" class="split" type="range" min="0" max="100" step="0.5" :aria-label="t.compare" />
          </div>
          <div v-else class="sides">
            <figure>
              <div class="pane nzi-checker"><img v-if="source" :src="source.url" :alt="t.before" /></div>
              <figcaption>{{ t.before }}</figcaption>
            </figure>
            <figure>
              <div class="pane nzi-checker">
                <img v-if="result?.url" :src="result.url" :alt="t.after" />
                <p v-else-if="result" class="no-preview">{{ t.noPreview }}</p>
              </div>
              <figcaption>{{ t.after }}</figcaption>
            </figure>
          </div>
        </section>

        <section class="stats" aria-live="polite">
          <dl>
            <div v-if="source?.info">
              <dt>{{ t.before }}</dt>
              <dd>
                <strong>{{ bytes(source.size) }}</strong>
                <span>{{ fmtName(source.info.format) }}, {{ source.info.width }} × {{ source.info.height }}</span>
              </dd>
            </div>
            <div v-if="result">
              <dt>{{ t.after }}</dt>
              <dd>
                <strong>{{ bytes(result.size) }}</strong>
                <span v-if="result.info.width">{{ fmtName(result.info.format) }}, {{ result.info.width }} × {{ result.info.height }}</span>
                <span v-if="delta" class="delta" :class="{ good: delta.smaller }">{{ delta.text }}</span>
              </dd>
            </div>
            <div v-if="result">
              <dt>{{ t.time }}</dt>
              <dd><strong>{{ ms(result.ms) }}</strong></dd>
            </div>
          </dl>
          <a v-if="result && downloadUrl" class="download" :href="downloadUrl" :download="result.name">{{ t.download }}</a>
        </section>
        <p v-if="runError" class="error run-error"><strong>{{ t.failed }}:</strong> {{ runError }}</p>

        <section class="panel p-code">
          <div class="code-head">
            <h2>{{ t.code }}</h2>
            <button type="button" class="chip" @click="copyCode">{{ codeCopied ? t.copied : t.copy }}</button>
          </div>
          <pre><code>{{ code }}</code></pre>
        </section>
      </div>
    </div>
  </div>
</template>

<style scoped>
.demo {
  max-width: 1360px;
  margin: 0 auto;
  padding: 20px 24px 64px;
}
.status {
  margin: 0 0 18px;
  font-size: 0.875rem;
  line-height: 1.5;
  color: var(--nzi-muted);
  padding-left: 14px;
  border-left: 3px solid var(--nzi-rule);
  max-width: 90ch;
}
.status.ready {
  border-left-color: var(--nzi-good);
}
.status.fatal {
  border-left-color: var(--nzi-bad);
  color: var(--nzi-ink);
}
.status.isolating,
.status.loading {
  border-left-color: var(--nzi-accent);
}
.dots::after {
  content: '…';
  animation: blink 1.2s steps(2) infinite;
}
@keyframes blink {
  50% {
    opacity: 0.2;
  }
}

.layout {
  display: grid;
  grid-template-columns: 360px minmax(0, 1fr);
  gap: 20px;
  align-items: start;
}
.aside,
.main {
  display: flex;
  flex-direction: column;
  gap: 16px;
  min-width: 0;
}

.panel {
  background: var(--nzi-raised);
  border: 1px solid var(--nzi-rule);
  border-radius: 10px;
  padding: 16px;
}
.panel h2 {
  margin: 0;
  font-size: 1rem;
  font-weight: 700;
  font-stretch: 110%;
  letter-spacing: -0.005em;
}
.hint {
  margin: 4px 0 12px;
  font-size: 0.82rem;
  line-height: 1.45;
  color: var(--nzi-muted);
}
.note {
  margin: 12px 0 0;
  font-size: 0.8rem;
  line-height: 1.45;
  color: var(--nzi-muted);
  background: var(--nzi-sunken);
  border-radius: 6px;
  padding: 8px 10px;
}
.error {
  margin: 10px 0 0;
  font-size: 0.85rem;
  line-height: 1.45;
  color: var(--nzi-bad);
  overflow-wrap: anywhere;
}

/* --- controls --- */
.file {
  display: flex;
  align-items: center;
  justify-content: center;
  height: 40px;
  border-radius: 8px;
  background: var(--nzi-accent);
  color: var(--nzi-on-accent);
  font-weight: 640;
  font-size: 0.92rem;
  cursor: pointer;
  position: relative;
}
.file:hover {
  background: var(--nzi-accent-hover);
}
.file:focus-within {
  outline: 2px solid var(--nzi-accent);
  outline-offset: 2px;
}
.file.disabled {
  opacity: 0.5;
  cursor: default;
}
.file input {
  position: absolute;
  opacity: 0;
  width: 1px;
  height: 1px;
}
.samples {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  margin-top: 12px;
}
.chip {
  font-size: 0.8rem;
  font-weight: 560;
  padding: 5px 10px;
  border-radius: 999px;
  border: 1px solid var(--nzi-rule);
  background: var(--nzi-paper);
  color: var(--nzi-ink);
  line-height: 1.3;
}
.chip:hover:not(:disabled) {
  border-color: var(--nzi-faint);
}
.chip[aria-pressed='true'] {
  border-color: var(--nzi-accent);
  background: var(--nzi-accent-soft);
  color: var(--nzi-accent);
}
.chip:disabled {
  opacity: 0.5;
}
.field {
  display: flex;
  flex-direction: column;
  gap: 4px;
  margin-top: 10px;
  font-size: 0.8rem;
  color: var(--nzi-muted);
  min-width: 0;
}
.field > span {
  display: flex;
  justify-content: space-between;
  gap: 8px;
}
.field output {
  color: var(--nzi-ink);
  font-variant-numeric: tabular-nums;
  font-weight: 600;
}
.field small {
  color: var(--nzi-faint);
  font-size: 0.75rem;
  line-height: 1.4;
}
.field input[type='text'],
.field input[type='number'],
.field select {
  height: 34px;
  border: 1px solid var(--nzi-rule);
  border-radius: 6px;
  padding: 0 8px;
  background: var(--nzi-raised);
  color: var(--nzi-ink);
  font-size: 0.875rem;
  width: 100%;
  min-width: 0;
}
.field select:disabled {
  opacity: 0.5;
}
.field input[type='range'] {
  width: 100%;
  accent-color: var(--nzi-accent);
}
.grid2 {
  display: grid;
  grid-template-columns: 1fr 1fr;
  gap: 0 10px;
}
.check {
  display: flex;
  align-items: center;
  gap: 8px;
  font-size: 0.85rem;
  margin-top: 12px;
}
.check input {
  accent-color: var(--nzi-accent);
}

/* --- operations --- */
.ops {
  list-style: none;
  margin: 0;
  padding: 0;
  display: flex;
  flex-direction: column;
  gap: 4px;
}
.op-body {
  padding-bottom: 6px;
}
.op {
  border: 1px solid var(--nzi-rule);
  border-radius: 8px;
  padding: 5px 10px;
  background: var(--nzi-paper);
  margin: 0;
}
.op-head {
  display: flex;
  align-items: center;
  gap: 10px;
  cursor: pointer;
  min-height: 26px;
}
.op-head input {
  accent-color: var(--nzi-accent);
  width: 16px;
  height: 16px;
  margin: 0;
}
.op:not(.on) code {
  color: var(--nzi-muted);
}
.op.on {
  border-color: color-mix(in srgb, var(--nzi-accent) 45%, var(--nzi-rule));
}
.after-ops {
  margin: 10px 0 0;
}
.op-head code {
  font-family: var(--vp-font-family-mono);
  font-size: 0.82rem;
  color: var(--nzi-ink);
}
.op-body .field:first-child,
.op-body.grid2 .field:nth-child(2) {
  margin-top: 6px;
}

/* --- output formats --- */
.formats {
  border: 0;
  margin: 12px 0 0;
  padding: 0;
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
}
.formats legend {
  font-size: 0.75rem;
  color: var(--nzi-faint);
  margin-bottom: 6px;
  padding: 0;
}
.seg {
  position: relative;
}
.seg input {
  position: absolute;
  opacity: 0;
  inset: 0;
  margin: 0;
  cursor: pointer;
}
.seg span {
  display: inline-block;
  padding: 5px 10px;
  border-radius: 6px;
  border: 1px solid var(--nzi-rule);
  font-size: 0.82rem;
  font-weight: 560;
  background: var(--nzi-paper);
}
.seg.mono span {
  font-family: var(--vp-font-family-mono);
  font-size: 0.75rem;
  font-weight: 500;
}
.seg input:checked + span {
  background: var(--nzi-accent);
  border-color: var(--nzi-accent);
  color: var(--nzi-on-accent);
}
.seg input:focus-visible + span {
  outline: 2px solid var(--nzi-accent);
  outline-offset: 2px;
}
.opts {
  margin-top: 6px;
}

/* --- viewer --- */
.viewer {
  background: var(--nzi-raised);
  border: 1px solid var(--nzi-rule);
  border-radius: 10px;
  padding: 10px;
  position: relative;
}
.viewer.dragging {
  border-color: var(--nzi-accent);
  box-shadow: 0 0 0 3px var(--nzi-accent-soft);
}
.viewer-bar {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  margin-bottom: 8px;
}
.toggle {
  display: inline-flex;
  background: var(--nzi-sunken);
  border-radius: 7px;
  padding: 2px;
}
.toggle button {
  font-size: 0.8rem;
  font-weight: 600;
  padding: 4px 10px;
  border-radius: 5px;
  color: var(--nzi-muted);
}
.toggle button[aria-pressed='true'] {
  background: var(--nzi-raised);
  color: var(--nzi-ink);
  box-shadow: 0 1px 2px rgba(0, 0, 0, 0.12);
}
.running {
  font-size: 0.8rem;
  color: var(--nzi-muted);
  font-variant-numeric: tabular-nums;
}
.progress {
  height: 2px;
  margin: 0 0 6px;
  border-radius: 2px;
  background: transparent;
  overflow: hidden;
  position: relative;
}
.progress.on::after {
  content: '';
  position: absolute;
  inset: 0 auto 0 0;
  width: 30%;
  background: var(--nzi-accent);
  animation: sweep 1s ease-in-out infinite;
}
@keyframes sweep {
  from {
    transform: translateX(-100%);
  }
  to {
    transform: translateX(340%);
  }
}
.stage {
  position: relative;
  width: 100%;
  max-height: 68vh;
  border-radius: 6px;
  overflow: hidden;
  margin: 0 auto;
}
.img {
  position: absolute;
  inset: 0;
  width: 100%;
  height: 100%;
  object-fit: contain;
  user-select: none;
  -webkit-user-drag: none;
}
.divider {
  position: absolute;
  top: 0;
  bottom: 0;
  width: 2px;
  margin-left: -1px;
  background: #fff;
  box-shadow: 0 0 0 1px rgba(0, 0, 0, 0.25);
  pointer-events: none;
}
.divider span {
  position: absolute;
  top: 50%;
  left: 50%;
  width: 28px;
  height: 28px;
  margin: -14px 0 0 -14px;
  border-radius: 50%;
  background: #fff;
  box-shadow: 0 1px 4px rgba(0, 0, 0, 0.35);
}
.divider span::before {
  content: '';
  position: absolute;
  inset: 9px 7px;
  border-left: 2px solid #555;
  border-right: 2px solid #555;
}
.split {
  position: absolute;
  inset: 0;
  width: 100%;
  height: 100%;
  margin: 0;
  opacity: 0;
  cursor: ew-resize;
}
.split:focus-visible ~ .divider,
.stage:has(.split:focus-visible) .divider span {
  outline: 2px solid var(--nzi-accent);
}
.tag {
  position: absolute;
  top: 8px;
  font-size: 0.72rem;
  font-weight: 650;
  padding: 2px 7px;
  border-radius: 4px;
  background: rgba(20, 20, 22, 0.72);
  color: #fff;
  pointer-events: none;
}
.tag.left {
  left: 8px;
}
.tag.right {
  right: 8px;
}
.no-preview {
  position: absolute;
  inset: 0;
  margin: auto;
  height: fit-content;
  max-width: 34ch;
  text-align: center;
  font-size: 0.85rem;
  background: var(--nzi-raised);
  color: var(--nzi-muted);
  padding: 10px 14px;
  border-radius: 8px;
  border: 1px solid var(--nzi-rule);
}
.sides {
  display: grid;
  grid-template-columns: 1fr 1fr;
  gap: 10px;
}
.sides figure {
  margin: 0;
}
.pane {
  position: relative;
  aspect-ratio: 1;
  border-radius: 6px;
  overflow: hidden;
}
.pane img {
  position: absolute;
  inset: 0;
  width: 100%;
  height: 100%;
  object-fit: contain;
}
.sides figcaption {
  font-size: 0.8rem;
  color: var(--nzi-muted);
  margin-top: 6px;
}

/* --- stats --- */
.stats {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px 24px;
  padding: 2px 4px;
}
.stats dl {
  display: flex;
  flex-wrap: wrap;
  gap: 10px 32px;
  margin: 0;
}
.stats dt {
  font-size: 0.75rem;
  color: var(--nzi-faint);
}
.stats dd {
  margin: 2px 0 0;
  display: flex;
  flex-wrap: wrap;
  align-items: baseline;
  gap: 4px 10px;
  font-size: 0.85rem;
  color: var(--nzi-muted);
}
.stats strong {
  font-size: 1.35rem;
  font-weight: 720;
  font-stretch: 105%;
  color: var(--nzi-ink);
  font-variant-numeric: tabular-nums;
}
.delta {
  font-weight: 650;
  color: var(--nzi-bad);
}
.delta.good {
  color: var(--nzi-good);
}
.download {
  display: inline-flex;
  align-items: center;
  height: 40px;
  padding: 0 18px;
  border-radius: 8px;
  background: var(--nzi-accent);
  color: var(--nzi-on-accent);
  font-weight: 640;
  font-size: 0.92rem;
  text-decoration: none;
}
.download:hover {
  background: var(--nzi-accent-hover);
}
.run-error {
  margin: 0;
  padding: 0 4px;
}

/* --- code --- */
.code-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
}
.p-code pre {
  margin: 12px 0 0;
  padding: 12px 14px;
  background: var(--nzi-sunken);
  border-radius: 6px;
  overflow-x: auto;
  font-family: var(--vp-font-family-mono);
  font-size: 0.8rem;
  line-height: 1.6;
  color: var(--nzi-ink);
}

@media (max-width: 1000px) {
  .layout {
    grid-template-columns: 300px minmax(0, 1fr);
  }
}
@media (max-width: 820px) {
  .demo {
    padding: 14px 16px 48px;
  }
  .layout {
    display: flex;
    flex-direction: column;
    gap: 14px;
  }
  .aside,
  .main {
    display: contents;
  }
  .layout > * > * {
    width: 100%;
  }
  .p-source {
    order: 1;
  }
  .viewer {
    order: 2;
  }
  .stats {
    order: 3;
  }
  .run-error {
    order: 3;
  }
  .p-pipeline {
    order: 4;
  }
  .p-output {
    order: 5;
  }
  .p-code {
    order: 6;
  }
  .stats strong {
    font-size: 1.15rem;
  }
}
</style>
