<script setup lang="ts">
// The landing page's colour checker card: the 24 patches of a ColorChecker
// Classic (sRGB values), each one a format or a runtime. Formats upstream
// does not decode are hatched.
import { computed } from 'vue'
import { useData } from 'vitepress'

const { lang } = useData()
const vi = computed(() => lang.value.startsWith('vi'))

type Kind = 'rw' | 'r' | 'w' | 'no' | 'run'
const PATCHES: [string, string, Kind, string?, string?][] = [
  ['#735244', 'PNG', 'rw'],
  ['#C29682', 'JPEG', 'rw'],
  ['#627A9D', 'WebP', 'rw'],
  ['#576C43', 'AVIF', 'rw'],
  ['#8580B1', 'JPEG XL', 'r'],
  ['#67BDAA', 'HEIC', 'rw', 'macOS, Windows'],
  ['#D67E2C', 'TIFF', 'rw'],
  ['#505BA6', 'SVG', 'r', 'render', 'kết xuất'],
  ['#C15A63', 'BMP', 'rw'],
  ['#5E3C6C', 'ICO', 'rw'],
  ['#9DBC40', 'PNM', 'rw'],
  ['#E0A32E', 'TGA', 'w'],
  ['#383D96', 'DDS', 'r'],
  ['#469449', 'HDR', 'r'],
  ['#AF363C', 'GIF', 'no'],
  ['#E7C71F', 'OpenEXR', 'no'],
  ['#BB5695', 'QOI', 'no'],
  ['#0885A1', 'Farbfeld', 'no'],
  ['#F3F3F2', 'Node.js', 'run', '22 or later', '22 trở lên'],
  ['#C8C8C8', 'Bun', 'run', 'native or wasm', 'native hoặc wasm'],
  ['#A0A0A0', 'Deno', 'run', 'native or wasm', 'native hoặc wasm'],
  ['#7A7A79', 'Browsers', 'run', 'wasm, threads', 'wasm, đa luồng'],
  ['#555555', '8 targets', 'run', 'Linux, Mac, Win'],
  ['#343434', 'wasm32', 'run', 'wasi-threads'],
]

const KIND_EN: Record<Kind, string> = { rw: 'read, write', r: 'read', w: 'write', no: 'fails, as upstream', run: '' }
const KIND_VI: Record<Kind, string> = { rw: 'đọc, ghi', r: 'đọc', w: 'ghi', no: 'lỗi, như upstream', run: '' }
const NAME_VI: Record<string, string> = { Browsers: 'Trình duyệt', '8 targets': '8 nền tảng' }

function ink(hex: string) {
  const c = [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16) / 255).map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4))
  const L = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
  return L > 0.22 ? '#111' : '#fff'
}

const patches = computed(() =>
  PATCHES.map(([color, name, kind, sub, subVi]) => ({
    color,
    ink: ink(color),
    name: (vi.value && NAME_VI[name]) || name,
    kind,
    detail: [vi.value ? KIND_VI[kind] : KIND_EN[kind], vi.value ? subVi ?? sub : sub].filter(Boolean).join('; '),
  })),
)
</script>

<template>
  <figure class="card">
    <ul class="grid">
      <li
        v-for="p in patches"
        :key="p.name"
        class="patch"
        :class="[`k-${p.kind}`]"
        :style="{ background: p.color, color: p.ink }"
      >
        <strong>{{ p.name }}</strong>
        <span>{{ p.detail }}</span>
      </li>
    </ul>
    <figcaption>
      <template v-if="vi">Mỗi ô là một định dạng (đọc / ghi) hoặc một môi trường chạy. Ô gạch chéo: định dạng mà @napi-rs/image cũng không đọc, báo cùng thông điệp lỗi.</template>
      <template v-else>Each patch is a format (read / write) or a place it runs. Hatched: formats @napi-rs/image does not read either, failing with its message.</template>
    </figcaption>
  </figure>
</template>

<style scoped>
.card {
  margin: 0;
}
.grid {
  list-style: none;
  margin: 0;
  padding: 14px;
  display: grid;
  grid-template-columns: repeat(6, minmax(0, 1fr));
  gap: 8px;
  background: #1c1c1c;
  border-radius: 14px;
  box-shadow: 0 1px 0 rgba(255, 255, 255, 0.06) inset, 0 18px 40px -24px rgba(0, 0, 0, 0.55);
}
.patch {
  position: relative;
  aspect-ratio: 1;
  border-radius: 5px;
  padding: 8px 8px 7px;
  display: flex;
  flex-direction: column;
  justify-content: flex-end;
  gap: 2px;
  overflow: hidden;
  margin: 0;
}
.patch strong {
  font-size: 0.95rem;
  font-stretch: 85%;
  font-weight: 720;
  line-height: 1.05;
  letter-spacing: -0.01em;
}
.patch span {
  font-size: 0.68rem;
  line-height: 1.2;
  font-stretch: 85%;
  opacity: 0.82;
}
.k-run {
  aspect-ratio: 1 / 0.72;
}
.k-no::before {
  content: '';
  position: absolute;
  inset: 0;
  background: repeating-linear-gradient(135deg, rgba(28, 28, 28, 0.55) 0 2px, transparent 2px 9px);
}
.k-no strong,
.k-no span {
  position: relative;
  background: rgba(28, 28, 28, 0.78);
  color: #fff;
  align-self: flex-start;
  padding: 0 4px;
  border-radius: 3px;
}
:global(.dark) .grid {
  box-shadow: 0 0 0 1px var(--nzi-rule), 0 18px 40px -24px rgba(0, 0, 0, 0.7);
}
figcaption {
  margin-top: 10px;
  font-size: 0.8rem;
  line-height: 1.5;
  color: var(--nzi-faint);
  max-width: 60ch;
}
@media (max-width: 520px) {
  .grid {
    grid-template-columns: repeat(4, minmax(0, 1fr));
    padding: 8px;
    gap: 5px;
  }
  .patch {
    padding: 5px;
  }
  .patch strong {
    font-size: 0.78rem;
  }
  .patch span {
    font-size: 0.58rem;
  }
  .k-run {
    aspect-ratio: 1 / 0.8;
  }
}
</style>
