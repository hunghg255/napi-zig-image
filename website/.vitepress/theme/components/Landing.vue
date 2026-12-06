<script setup lang="ts">
import { computed, ref } from 'vue'
import { useData, withBase } from 'vitepress'
import FormatGrid from './FormatGrid.vue'
import BenchChart from './BenchChart.vue'

const { lang } = useData()
const vi = computed(() => lang.value.startsWith('vi'))
const p = computed(() => (vi.value ? '/vi' : ''))

const T = {
  en: {
    title: 'Decode, transform and encode images in Node.js, Bun, Deno and the browser.',
    lead:
      'napi-zig-image is @napi-rs/image ported to Zig: the same Transformer class, options, defaults and error messages, on mozjpeg, libwebp, libavif and libjxl. Zig compiles all of it, C libraries included, into one addon per platform and one WebAssembly module.',
    demo: 'Open the live demo',
    start: 'Get started',
    copy: 'Copy',
    copied: 'Copied',
    speedTitle: 'Faster on the work people actually run',
    speedBody:
      'A whole pipeline (decode, EXIF rotate, resize, encode) with four tasks in flight, as upstream benchmarks it. The JPEG path uses mozjpeg instead of a pure-Rust baseline encoder: about twice the throughput of @napi-rs/image and files about 20% smaller at the same quality.',
    speedCaption: 'Pipeline throughput on a 4-vCPU Linux VM, Node 22.',
    sizeTitle: 'Smaller to install',
    sizeBody:
      'libaom, libjxl, an SVG renderer with text layout, and the rest, built by Zig with no CMake and no system libraries.',
    sizeCaption: 'Binary sizes.',
    allBench: 'All benchmarks',
    dropTitle: 'Change the import, keep the code',
    dropBody:
      'The API is the one in @napi-rs/image 1.16.0’s index.d.ts. PNG and WebP output, and every pixel operation on PNG input, match upstream byte for byte; so do losslessCompressPng and pngQuantize.',
    diffs: 'Where it differs',
    wasmTitle: 'The same library in a browser tab',
    wasmBody:
      'The wasm32-wasi-threads build runs every codec and operation of the native one, on a pool of Web Workers sharing one memory. The demo runs it on this site: drop in an image, chain operations, compare the output.',
    wasmLink: 'WebAssembly guide',
  },
  vi: {
    title: 'Giải mã, biến đổi và mã hoá ảnh trong Node.js, Bun, Deno và trình duyệt.',
    lead:
      'napi-zig-image là bản port của @napi-rs/image sang Zig: cùng lớp Transformer, cùng tuỳ chọn, giá trị mặc định và thông điệp lỗi, chạy trên mozjpeg, libwebp, libavif và libjxl. Zig biên dịch tất cả, kể cả các thư viện C, thành một addon cho mỗi nền tảng và một module WebAssembly.',
    demo: 'Mở demo trực tiếp',
    start: 'Bắt đầu',
    copy: 'Sao chép',
    copied: 'Đã chép',
    speedTitle: 'Nhanh hơn ở những việc thường làm nhất',
    speedBody:
      'Cả một pipeline (giải mã, xoay theo EXIF, resize, mã hoá) với bốn tác vụ chạy song song, đo như benchmark của upstream. Nhánh JPEG dùng mozjpeg thay vì encoder baseline viết bằng Rust: thông lượng gấp khoảng hai lần @napi-rs/image và file nhỏ hơn khoảng 20% ở cùng chất lượng.',
    speedCaption: 'Thông lượng pipeline trên VM Linux 4 vCPU, Node 22.',
    sizeTitle: 'Nhẹ hơn khi cài đặt',
    sizeBody:
      'libaom, libjxl, bộ kết xuất SVG có dàn chữ, và phần còn lại, đều do Zig biên dịch: không CMake, không thư viện hệ thống.',
    sizeCaption: 'Kích thước binary.',
    allBench: 'Xem tất cả benchmark',
    dropTitle: 'Đổi dòng import, giữ nguyên code',
    dropBody:
      'API giống hệt index.d.ts của @napi-rs/image 1.16.0. Ảnh PNG và WebP xuất ra, và mọi phép xử lý điểm ảnh trên đầu vào PNG, trùng từng byte với upstream; losslessCompressPng và pngQuantize cũng vậy.',
    diffs: 'Những chỗ khác biệt',
    wasmTitle: 'Cùng thư viện đó, trong một tab trình duyệt',
    wasmBody:
      'Bản build wasm32-wasi-threads chạy mọi codec và phép xử lý của bản native, trên một nhóm Web Worker dùng chung bộ nhớ. Trang demo chạy nó ngay trên site này: thả ảnh vào, xâu chuỗi các phép xử lý, so sánh kết quả.',
    wasmLink: 'Hướng dẫn WebAssembly',
  },
}
const t = computed(() => (vi.value ? T.vi : T.en))

const install = 'npm i @hunghg255/napi-zig-image'
const copied = ref(false)
async function copy() {
  try {
    await navigator.clipboard.writeText(install)
    copied.value = true
    setTimeout(() => (copied.value = false), 1600)
  } catch {}
}
</script>

<template>
  <div class="landing">
    <section class="hero">
      <div class="hero-text">
        <h1>{{ t.title }}</h1>
        <p class="lead">{{ t.lead }}</p>
        <div class="install">
          <code><span class="prompt" aria-hidden="true">$</span> {{ install }}</code>
          <button type="button" @click="copy">{{ copied ? t.copied : t.copy }}</button>
        </div>
        <div class="actions">
          <a class="btn primary" :href="withBase(`${p}/demo`)">{{ t.demo }}</a>
          <a class="btn" :href="withBase(`${p}/guide/getting-started`)">{{ t.start }}</a>
        </div>
      </div>
      <div class="hero-card">
        <FormatGrid />
      </div>
    </section>

    <section class="band">
      <div class="split">
        <div class="copy">
          <h2>{{ t.speedTitle }}</h2>
          <p>{{ t.speedBody }}</p>
          <a class="more" :href="withBase(`${p}/benchmarks`)">{{ t.allBench }}</a>
        </div>
        <BenchChart set="throughput" :caption="t.speedCaption" />
      </div>
      <div class="split">
        <div class="copy">
          <h2>{{ t.sizeTitle }}</h2>
          <p>{{ t.sizeBody }}</p>
        </div>
        <BenchChart set="size" :caption="t.sizeCaption" />
      </div>
    </section>

    <section class="band">
      <div class="split">
        <div class="copy">
          <h2>{{ t.dropTitle }}</h2>
          <p>{{ t.dropBody }}</p>
          <a class="more" :href="withBase(`${p}/guide/differences`)">{{ t.diffs }}</a>
        </div>
        <div class="code vp-doc"><slot name="code" /></div>
      </div>
    </section>

    <section class="band last">
      <div class="split">
        <div class="copy">
          <h2>{{ t.wasmTitle }}</h2>
          <p>{{ t.wasmBody }}</p>
          <div class="actions">
            <a class="btn primary" :href="withBase(`${p}/demo`)">{{ t.demo }}</a>
            <a class="btn" :href="withBase(`${p}/guide/webassembly`)">{{ t.wasmLink }}</a>
          </div>
        </div>
        <div class="code vp-doc"><slot name="browser" /></div>
      </div>
    </section>
  </div>
</template>

<style scoped>
.landing {
  max-width: 1200px;
  margin: 0 auto;
  padding: 0 24px 72px;
}
.hero {
  display: grid;
  grid-template-columns: minmax(0, 1.05fr) minmax(0, 1fr);
  gap: 56px;
  align-items: center;
  padding: 64px 0 72px;
}
h1 {
  font-size: clamp(2.1rem, 1.2rem + 3vw, 3.4rem);
  line-height: 1.04;
  font-weight: 780;
  font-stretch: 112%;
  letter-spacing: -0.025em;
  margin: 0;
  max-width: 17ch;
  /* The page's one entrance: the headline is resized, narrow to wide. */
  animation: resize 1.1s cubic-bezier(0.2, 0.7, 0.1, 1) both;
}
@keyframes resize {
  from {
    font-stretch: 62%;
    letter-spacing: 0;
  }
}
.lead {
  margin: 22px 0 0;
  font-size: 1.125rem;
  line-height: 1.65;
  color: var(--nzi-muted);
  max-width: 60ch;
}
.install {
  margin-top: 28px;
  display: inline-flex;
  align-items: center;
  gap: 4px;
  max-width: 100%;
  background: var(--nzi-raised);
  border: 1px solid var(--nzi-rule);
  border-radius: 8px;
  padding: 4px 4px 4px 14px;
}
.install code {
  font-family: var(--vp-font-family-mono);
  font-size: 0.95rem;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}
.prompt {
  color: var(--nzi-faint);
  user-select: none;
}
.install button {
  margin-left: 12px;
  font-size: 0.8rem;
  font-weight: 600;
  color: var(--nzi-muted);
  padding: 6px 10px;
  border-radius: 5px;
  background: var(--nzi-sunken);
}
.install button:hover {
  color: var(--nzi-ink);
}
.actions {
  margin-top: 18px;
  display: flex;
  flex-wrap: wrap;
  gap: 10px;
}
.btn {
  display: inline-flex;
  align-items: center;
  height: 42px;
  padding: 0 18px;
  border-radius: 8px;
  font-weight: 640;
  font-size: 0.95rem;
  border: 1px solid var(--nzi-rule);
  color: var(--nzi-ink);
  background: var(--nzi-raised);
  text-decoration: none;
  transition: background-color 0.15s, border-color 0.15s;
}
.btn:hover {
  border-color: var(--nzi-faint);
}
.btn.primary {
  background: var(--nzi-accent);
  border-color: var(--nzi-accent);
  color: var(--nzi-on-accent);
}
.btn.primary:hover {
  background: var(--nzi-accent-hover);
  border-color: var(--nzi-accent-hover);
}
.band {
  border-top: 1px solid var(--nzi-rule);
  padding: 56px 0 8px;
}
.split {
  display: grid;
  grid-template-columns: minmax(0, 0.8fr) minmax(0, 1.2fr);
  gap: 48px;
  align-items: start;
  margin-bottom: 40px;
}
.copy h2 {
  font-size: 1.6rem;
  line-height: 1.2;
  font-weight: 720;
  font-stretch: 112%;
  letter-spacing: -0.015em;
  margin: 18px 0 12px;
}
.copy p {
  color: var(--nzi-muted);
  line-height: 1.7;
  max-width: 52ch;
  margin: 0;
}
.more {
  display: inline-block;
  margin-top: 14px;
  font-weight: 620;
  color: var(--nzi-accent);
  text-underline-offset: 3px;
}
.code :deep(div[class*='language-']) {
  margin: 20px 0 0;
}
@media (max-width: 960px) {
  .hero {
    grid-template-columns: 1fr;
    gap: 40px;
    padding: 40px 0 48px;
  }
  .split {
    grid-template-columns: 1fr;
    gap: 8px;
  }
}
@media (max-width: 640px) {
  .landing {
    padding: 0 16px 56px;
  }
  .lead {
    font-size: 1.02rem;
  }
  .band {
    padding-top: 36px;
  }
  .code :deep(div[class*='language-']) {
    margin: 12px -16px 0;
    border-radius: 0;
  }
}
</style>
