<script setup lang="ts">
// Grouped horizontal bars: one row per operation, one thin bar per library.
// Rows measure different things, so each row has its own scale (its largest
// value spans the track); compare within a row, not across rows.
import { computed } from 'vue'
import { useData } from 'vitepress'
import { BENCH, SERIES } from '../data'

const props = defineProps<{ set: keyof typeof BENCH; caption?: string }>()
const { lang } = useData()
const vi = computed(() => lang.value.startsWith('vi'))
const data = computed(() => BENCH[props.set])

const fmt = (v: number) => {
  const digits = v >= 100 ? 0 : v >= 10 ? 1 : 2
  return v.toLocaleString(vi.value ? 'vi-VN' : 'en-US', { maximumFractionDigits: digits, minimumFractionDigits: 0 })
}

const rows = computed(() =>
  data.value.rows.map((row) => {
    const present = row.values.filter((v): v is number => v != null)
    const max = Math.max(...present)
    const best = data.value.higherIsBetter ? Math.max(...present) : Math.min(...present)
    return {
      label: (vi.value && row.vi) || row.label,
      bars: row.values.map((v, i) => {
        const key = data.value.series[i]
        return {
          key,
          name: SERIES[key].name,
          color: SERIES[key].color,
          value: v,
          pct: v == null ? 0 : Math.max(1.5, (v / max) * 100),
          best: v != null && v === best && present.length > 1,
          text: v == null ? (vi.value ? 'không có' : 'n/a') : `${fmt(v)} ${data.value.unit}`,
        }
      }),
    }
  }),
)

const direction = computed(() =>
  data.value.unit === 'MB'
    ? vi.value ? 'Ngắn hơn là nhỏ hơn.' : 'Shorter is smaller.'
    : data.value.higherIsBetter
    ? vi.value ? 'Dài hơn là nhanh hơn.' : 'Longer is faster.'
    : vi.value ? 'Ngắn hơn là nhanh hơn.' : 'Shorter is faster.',
)
const scaleNote = computed(() => (vi.value ? 'Mỗi hàng có thang đo riêng.' : 'Each row has its own scale.'))
</script>

<template>
  <figure class="bench">
    <div class="nzi-legend" role="list">
      <span v-for="key in data.series" :key="key" role="listitem"><i :style="{ background: SERIES[key].color }" />{{ SERIES[key].name }}</span>
    </div>
    <div class="rows">
      <div v-for="row in rows" :key="row.label" class="row">
        <div class="label">{{ row.label }}</div>
        <div class="bars">
          <div
            v-for="bar in row.bars"
            :key="bar.key"
            class="bar"
            :title="`${bar.name}: ${bar.text}`"
            :aria-label="`${row.label}, ${bar.name}: ${bar.text}`"
            role="img"
          >
            <span class="fill" :style="{ width: `calc(${bar.pct}% * var(--track))`, background: bar.value == null ? 'transparent' : bar.color }" />
            <span class="value" :class="{ best: bar.best, none: bar.value == null }">{{ bar.text }}</span>
          </div>
        </div>
      </div>
    </div>
    <figcaption>
      {{ [caption, direction, scaleNote].filter(Boolean).join(' ') }}
    </figcaption>
  </figure>
</template>

<style scoped>
.bench {
  margin: 20px 0 28px;
  padding: 18px 20px 14px;
  background: var(--nzi-raised);
  border: 1px solid var(--nzi-rule);
  border-radius: 10px;
}
.rows {
  margin-top: 14px;
}
.row {
  display: grid;
  grid-template-columns: minmax(150px, 34%) 1fr;
  gap: 14px;
  align-items: center;
  padding: 7px 0;
  border-top: 1px solid var(--nzi-rule);
}
.row:first-child {
  border-top: 0;
}
.label {
  font-size: 0.875rem;
  line-height: 1.35;
  font-stretch: 90%;
  color: var(--nzi-ink);
}
.bars {
  display: flex;
  flex-direction: column;
  gap: 2px;
  /* The share of the track a bar may take; the rest is room for its value. */
  --track: 0.72;
}
.bar {
  display: flex;
  align-items: center;
  gap: 8px;
  height: 14px;
}
.fill {
  display: block;
  height: 8px;
  border-radius: 0 4px 4px 0;
  flex: none;
}
.value {
  font-size: 0.75rem;
  font-variant-numeric: tabular-nums;
  font-stretch: 88%;
  color: var(--nzi-muted);
  white-space: nowrap;
}
.value.best {
  color: var(--nzi-ink);
  font-weight: 700;
}
.value.none {
  font-style: italic;
}
figcaption {
  margin-top: 10px;
  font-size: 0.8rem;
  color: var(--nzi-faint);
}
@media (max-width: 640px) {
  .bench {
    padding: 14px 14px 10px;
  }
  .row {
    grid-template-columns: 1fr;
    gap: 6px;
  }
  .bars {
    --track: 0.66;
  }
}
</style>
