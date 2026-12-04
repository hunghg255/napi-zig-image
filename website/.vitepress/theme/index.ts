import DefaultTheme from 'vitepress/theme'
import type { Theme } from 'vitepress'
import '@fontsource-variable/archivo/standard.css'
import '@fontsource-variable/jetbrains-mono'
import './style.css'
import Landing from './components/Landing.vue'
import BenchChart from './components/BenchChart.vue'
import FormatGrid from './components/FormatGrid.vue'
import Demo from './components/Demo.vue'

export default {
  extends: DefaultTheme,
  enhanceApp({ app }) {
    app.component('Landing', Landing)
    app.component('BenchChart', BenchChart)
    app.component('FormatGrid', FormatGrid)
    app.component('Demo', Demo)
  },
} satisfies Theme
