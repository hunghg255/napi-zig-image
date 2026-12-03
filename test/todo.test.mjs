// Upstream test files whose features are not ported yet: listed as todo
// so the gap stays visible in the test report.
import { test } from 'node:test'

const svg = [
  'SVG content fills the canvas, not just a corner (issue #159)',
  'SVG with fractional non-square size keeps aspect ratio (issue #159)',
  'degenerate sub-pixel SVG does not silently render blank (issue #159)',
  'thin high-aspect-ratio SVG renders without exploding the raster (issue #159)',
  'oversized SVG errors cleanly instead of OOM (issue #159)',
  'SVG with a sub-pixel axis renders instead of being rejected (issue #159)',
  'SVG size guard cannot be bypassed by rounding (issue #159)',
  'SVG with a sub-pixel short axis errors instead of rendering blank (issue #159)',
  'near-1000 fractional SVG is not needlessly upscaled (issue #159)',
  'semi-transparent SVG background is straight (demultiplied) RGBA (issue #159)',
  'SVG input reports format "svg" (#158)',
  'SVG metadata() reflects pending resize (#158)',
]
for (const name of svg) test(`transformer-svg: ${name}`, { todo: 'SVG rendering (resvg) is not ported yet' })

test('heic.spec.mjs (HEIC through ImageIO / WIC)', { todo: 'HEIC is not ported yet' })
test('jxl.spec.mjs (JPEG XL decoding)', { todo: 'JPEG XL decoding is not ported yet' })
