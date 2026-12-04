// fromSvg() against @napi-rs/image (resvg). Sizes, errors and backgrounds
// must be identical. Pixels come from a different renderer (lunasvg +
// plutovg here, resvg + tiny-skia upstream), so they are compared with a
// metric: per pixel, the largest absolute difference over the
// premultiplied R, G, B and A channels (0-255). A pixel "differs" when
// that is above 32. Thresholds, for every rendering case below: at
// most 0.5% of the pixels may differ, and the mean difference must stay
// below 1.0. Anti-aliasing differences along edges stay well inside this;
// a missing or misplaced shape, gradient or clip does not. SVG_DIFF=1
// prints the numbers.
import { test } from 'node:test'
import assert from 'node:assert/strict'

import * as upstream from '@napi-rs/image'
import * as zig from '../index.mjs'
import { fixture } from './helpers.mjs'

const NS = 'xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"'

function outcome(mod, input, background) {
  try {
    const t = mod.Transformer.fromSvg(input, background)
    const { width, height, format } = t.metadataSync()
    return { width, height, format, pixels: t.rawPixelsSync() }
  } catch (e) {
    return { code: e.code, message: e.message }
  }
}

export function pixelDiff(a, b) {
  let differ = 0, sum = 0
  const n = a.length / 4
  for (let i = 0; i < a.length; i += 4) {
    const aa = a[i + 3], ba = b[i + 3]
    let m = Math.abs(aa - ba)
    for (let c = 0; c < 3; c++) {
      const d = Math.abs(Math.round((a[i + c] * aa) / 255) - Math.round((b[i + c] * ba) / 255))
      if (d > m) m = d
    }
    sum += m
    if (m > 32) differ++
  }
  return { differ: differ / n, mean: sum / n }
}

function same(input, background) {
  const want = outcome(upstream, input, background)
  const got = outcome(zig, input, background)
  delete want.pixels
  delete got.pixels
  assert.deepEqual(got, want)
}

test('raster size, format and errors match upstream', () => {
  const cases = [
    `<svg ${NS} width="10" height="20"/>`,
    `<svg ${NS} width="300" height="200"/>`,
    `<svg ${NS} width="999.6" height="999.6"/>`,
    `<svg ${NS} width="1000.4" height="3"/>`,
    `<svg ${NS} viewBox="0 0 30 10"/>`,
    `<svg ${NS} width="40" viewBox="0 0 30 10"/>`,
    `<svg ${NS} height="40" viewBox="0 0 30 10"/>`,
    `<svg ${NS} width="50%" height="10"/>`,
    `<svg ${NS} width="50%" height="10" viewBox="0 0 30 10"/>`,
    `<svg ${NS} width="2in" height="3cm"/>`,
    `<svg ${NS} width="2em" height="3ex" font-size="20"/>`,
    `<svg ${NS}><circle cx="300" cy="50" r="40"/></svg>`,
    `<svg ${NS} width="100%"><rect x="10" y="20" width="30" height="40"/></svg>`,
    '<svg/>',
    '﻿<svg width="7" height="9"/>',
    '<s:svg xmlns:s="http://www.w3.org/2000/svg" width="7" height="9"/>',
    // Errors.
    '',
    '<svg',
    'not xml',
    '<svg xmlns="http://example.com"/>',
    '<html/>',
    '<svg><g></svg>',
    '<svg a="1" a="2"/>',
    '<svg>&unknown;</svg>',
    '<!DOCTYPE svg [<!ENTITY a "&b;"><!ENTITY b "&a;">]><svg>&a;</svg>',
    `<svg ${NS} width="0" height="10"/>`,
    `<svg ${NS} width="-5" height="10"/>`,
    `<svg ${NS} width="abc" height="10"/>`,
    `<svg ${NS} viewBox="0 0 0 10"/>`,
    `<svg ${NS} width="20000" height="20000"/>`,
    `<svg ${NS} width="2000" height="0.1"/>`,
    `<svg ${NS} width="1.5" height="178955968"/>`,
    `<svg ${NS} width="1e-39" height="1e-39"/>`,
    '<svg>' + '<g>'.repeat(1100) + '</g>'.repeat(1100) + '</svg>',
  ]
  for (const svg of cases) {
    same(svg)
    same(Buffer.from(svg))
  }
})

test('svgz (gzip) input and encoding errors match upstream', async () => {
  const { gzipSync } = await import('node:zlib')
  same(gzipSync(Buffer.from(`<svg ${NS} width="12" height="34"/>`)))
  same(Buffer.from([0x1f, 0x8b, 1, 2, 3]))
  same(Buffer.from([0x3c, 0x73, 0x76, 0x67, 0xff, 0x2f, 0x3e]))
})

test('argument type errors match upstream', () => {
  const svg = '<svg width="2" height="2"/>'
  for (const input of [123, null, undefined, {}, [], new Uint16Array(2), new ArrayBuffer(4), true]) same(input)
  same(new Uint8Array(Buffer.from(svg)))
  for (const bg of [123, true, {}, { a: 1 }, [1, 2], () => {}, function named() {}, Symbol('s'), 10n]) same(svg, bg)
})

test('background colors parse like svgtypes', () => {
  const svg = `<svg ${NS} width="1" height="1"/>`
  const colors = [
    undefined, null, '', ' ', 'red', 'RED', ' red ', 'transparent', 'currentColor', 'nope', '#abc', '#abcd',
    '#aabbcc', '#aabbcc80', '#abcde', '#gggggg', 'rgb(10,20,30)', 'rgb(10 20 30)', 'rgb(10, 20, 30, 0.5)',
    'rgba(10, 20, 30, .8)', 'rgba(10,20,30,50%)', 'rgb(10%, 50%, 100%)', 'rgb(300, -5, 20)', 'rgb(1.5, 2.5, 3.5)',
    'hsl(120, 100%, 50%)', 'hsla(120 100% 25%)', 'rgb(1,2,3', 'rgb(1,2,3) x',
    'rgba(10,20,30,2)', 'rgba(10,20,30,-1)', 'red;', 'rébecca', 'rgb(none 0 0)',
  ]
  for (const bg of colors) {
    const want = outcome(upstream, svg, bg)
    const got = outcome(zig, svg, bg)
    if (want.pixels) want.pixels = [...want.pixels.subarray(0, 4)]
    if (got.pixels) got.pixels = [...got.pixels.subarray(0, 4)]
    assert.deepEqual(got, want, `background ${JSON.stringify(bg)}`)
  }
})

// Upstream's source asks for svgtypes 0.16, which resolves to 0.16.2; the
// published @napi-rs/image 1.16.0 binary was built with 0.16.1, which does
// not know these forms yet (it throws "invalid value" / "invalid number").
// Expected values come from svgtypes 0.16.2 itself (straight RGBA, after
// the premultiply / demultiply round trip, so within 1).
test('background colors added in svgtypes 0.16.2', () => {
  const svg = `<svg ${NS} width="1" height="1"/>`
  const colors = {
    'hwb(90 10% 20%)': [115, 204, 26, 255],
    'hsl(120deg 100% 50%)': [0, 255, 0, 255],
    'hsl(0.25turn, 100%, 50%)': [128, 255, 0, 255],
    'rgb(10 20 30 / 0.5)': [10, 20, 30, 128],
    'hsla(240 50% 50% / 0.3)': [64, 64, 191, 77],
  }
  for (const [bg, want] of Object.entries(colors)) {
    const px = zig.Transformer.fromSvg(svg, bg).rawPixelsSync().subarray(0, 4)
    assert.equal(px[3], want[3], bg)
    for (let c = 0; c < 3; c++) assert.ok(Math.abs(px[c] - want[c]) <= 1, `${bg}: ${[...px]} vs ${want}`)
  }
})

// Rendering. Each case is drawn by both and compared with pixelDiff.
const shapes = {
  'debian logo (input-debian.svg)': fixture('input-debian.svg'),
  'basic shapes': `<svg ${NS} width="120" height="80">
    <rect x="5" y="5" width="50" height="30" rx="6" fill="#c33"/>
    <circle cx="90" cy="20" r="15" fill="none" stroke="navy" stroke-width="4"/>
    <ellipse cx="30" cy="60" rx="25" ry="12" fill="green" opacity="0.6"/>
    <line x1="60" y1="45" x2="115" y2="75" stroke="black" stroke-width="3" stroke-linecap="round"/>
    <polygon points="70,75 85,45 100,75" fill="orange" stroke="purple" stroke-linejoin="round"/>
  </svg>`,
  paths: `<svg ${NS} viewBox="0 0 100 100" width="200" height="200">
    <path d="M10 80 C 40 10, 65 10, 95 80 S 150 150, 180 80" fill="none" stroke="teal" stroke-width="3"/>
    <path d="M10 10 h 30 v 30 h -30 z M15 15 v 20 h 20 v -20 z" fill="#333" fill-rule="evenodd"/>
    <path d="M60 20 a 15 10 30 1 1 20 20 q 5 10 -10 15 t -10 10" fill="gold" stroke="black"/>
    <polyline points="5,95 20,85 35,95 50,85" fill="none" stroke="red" stroke-dasharray="4 2"/>
  </svg>`,
  gradients: `<svg ${NS} width="200" height="100">
    <defs>
      <linearGradient id="l" x1="0" x2="1"><stop offset="0" stop-color="red"/><stop offset="1" stop-color="blue" stop-opacity="0.5"/></linearGradient>
      <radialGradient id="r" cx="0.5" cy="0.5" r="0.5" fx="0.3" fy="0.3"><stop offset="0" stop-color="white"/><stop offset="1" stop-color="black"/></radialGradient>
      <linearGradient id="s" href="#l" spreadMethod="reflect" x2="0.25"/>
    </defs>
    <rect width="90" height="40" fill="url(#l)"/>
    <circle cx="150" cy="50" r="45" fill="url(#r)"/>
    <rect y="50" width="90" height="45" fill="url(#s)"/>
  </svg>`,
  'transforms, use and symbols': `<svg ${NS} width="160" height="120">
    <defs><symbol id="sym" viewBox="0 0 10 10"><path d="M0 0 L10 5 L0 10z" fill="crimson"/></symbol>
    <g id="star"><rect width="20" height="20" fill="slateblue"/></g></defs>
    <use xlink:href="#sym" x="10" y="10" width="40" height="40"/>
    <use href="#star" transform="translate(80 20) rotate(30) scale(1.5)"/>
    <g transform="matrix(1 0.3 -0.2 1 20 60)" opacity="0.7"><use href="#star"/><use href="#star" x="30"/></g>
  </svg>`,
  'clip paths and masks': `<svg ${NS} width="150" height="100">
    <clipPath id="c"><circle cx="40" cy="50" r="35"/></clipPath>
    <mask id="m"><rect width="150" height="100" fill="white"/><circle cx="110" cy="50" r="20" fill="black"/></mask>
    <rect width="80" height="100" fill="darkgreen" clip-path="url(#c)"/>
    <rect x="75" y="10" width="70" height="80" fill="tomato" mask="url(#m)"/>
  </svg>`,
  'strokes and markers': `<svg ${NS} width="200" height="100">
    <marker id="a" viewBox="0 0 10 10" refX="5" refY="5" markerWidth="6" markerHeight="6" orient="auto"><path d="M0 0 L10 5 L0 10z"/></marker>
    <polyline points="10,90 50,20 90,80 130,30" fill="none" stroke="#06c" stroke-width="2" marker-end="url(#a)" marker-mid="url(#a)"/>
    <rect x="140" y="20" width="50" height="60" fill="none" stroke="black" stroke-width="6" stroke-linejoin="bevel" stroke-dasharray="10 5" stroke-dashoffset="3"/>
  </svg>`,
  'styles and inheritance': `<svg ${NS} width="100" height="100">
    <style>.a { fill: #8a2be2 } #b { stroke: orange; stroke-width: 5px } rect + circle { fill-opacity: .5 }</style>
    <g fill="olive" style="opacity:.9">
      <rect class="a" width="50" height="50"/>
      <circle id="b" cx="60" cy="60" r="30"/>
      <rect x="10" y="70" width="20" height="20" fill="currentColor" color="hotpink"/>
    </g>
  </svg>`,
  'nested svg and preserveAspectRatio': `<svg ${NS} width="200" height="100" viewBox="0 0 400 200">
    <svg x="10" y="10" width="180" height="180" viewBox="0 0 10 20" preserveAspectRatio="xMaxYMid meet"><rect width="10" height="20" fill="steelblue"/></svg>
    <svg x="200" y="10" width="180" height="90" viewBox="0 0 10 10" preserveAspectRatio="xMinYMin slice"><circle cx="5" cy="5" r="5" fill="peru"/></svg>
  </svg>`,
  'pattern fill': `<svg ${NS} width="100" height="100">
    <pattern id="p" width="20" height="20" patternUnits="userSpaceOnUse"><rect width="10" height="10" fill="black"/><circle cx="15" cy="15" r="4" fill="red"/></pattern>
    <rect width="100" height="100" fill="url(#p)"/>
  </svg>`,
  'radii: SVG 2 auto, negative and dashed': `<svg ${NS} width="200" height="100">
    <ellipse cx="40" cy="50" ry="30" fill="teal"/>
    <ellipse cx="110" cy="50" rx="-5" ry="20" fill="navy"/>
    <rect x="140" y="10" width="50" height="40" ry="10" fill="none" stroke="black" stroke-width="4" stroke-dasharray="12 6"/>
    <circle cx="165" cy="75" r="18" fill="none" stroke="crimson" stroke-width="5" stroke-dasharray="10 5"/>
  </svg>`,
  'switch, a and conditional processing': `<svg ${NS} width="100" height="50">
    <switch><rect requiredExtensions="http://example.com/x" width="100" height="50" fill="red"/><rect width="100" height="50" fill="green"/></switch>
    <a href="https://example.com"><circle cx="25" cy="25" r="20" fill="blue"/></a>
    <rect x="60" width="40" height="50" fill="red" systemLanguage="xx"/>
  </svg>`,
  'filters: blur, offset, flood, merge and composite': `<svg ${NS} width="200" height="120">
    <filter id="shadow"><feGaussianBlur in="SourceAlpha" stdDeviation="3"/><feOffset dx="4" dy="4" result="b"/>
      <feFlood flood-color="navy" flood-opacity="0.6"/><feComposite in2="b" operator="in"/>
      <feMerge><feMergeNode/><feMergeNode in="SourceGraphic"/></feMerge></filter>
    <filter id="blur" x="-20%" y="-20%" width="140%" height="140%"><feGaussianBlur stdDeviation="1.5 4"/></filter>
    <rect x="10" y="10" width="70" height="50" rx="8" fill="tomato" filter="url(#shadow)"/>
    <circle cx="140" cy="50" r="30" fill="seagreen" filter="url(#blur)"/>
    <path d="M20 100 h160" stroke="black" stroke-width="4" filter="drop-shadow(2px 3px 1px rgba(0,0,0,.5))"/>
  </svg>`,
  'filters: color matrix, transfer, morphology, convolve': `<svg ${NS} width="200" height="100">
    <linearGradient id="g"><stop offset="0" stop-color="gold"/><stop offset="1" stop-color="purple"/></linearGradient>
    <filter id="a"><feColorMatrix type="hueRotate" values="90"/><feComponentTransfer><feFuncR type="gamma" exponent="2"/><feFuncB type="table" tableValues="1 0"/></feComponentTransfer></filter>
    <filter id="b"><feMorphology operator="dilate" radius="2"/><feConvolveMatrix order="3" kernelMatrix="1 0 0 0 1 0 0 0 -1"/></filter>
    <rect x="5" y="5" width="90" height="90" fill="url(#g)" filter="url(#a)"/>
    <g filter="url(#b) saturate(30%)"><circle cx="150" cy="50" r="25" fill="none" stroke="crimson" stroke-width="4"/></g>
  </svg>`,
  'filters: lighting, turbulence, displacement and tile': `<svg ${NS} width="200" height="100">
    <filter id="l"><feGaussianBlur in="SourceAlpha" stdDeviation="2"/><feSpecularLighting surfaceScale="4" specularExponent="12" lighting-color="#eee"><fePointLight x="30" y="10" z="40"/></feSpecularLighting><feComposite in2="SourceAlpha" operator="in"/></filter>
    <filter id="t" x="0" y="0" width="1" height="1"><feTurbulence baseFrequency="0.05" numOctaves="2" seed="3"/><feDisplacementMap in="SourceGraphic" scale="8" xChannelSelector="R" yChannelSelector="G"/></filter>
    <filter id="i" x="0" y="0" width="1" height="1"><feFlood flood-color="orange" x="0" y="0" width="10" height="10"/><feTile/></filter>
    <circle cx="35" cy="50" r="30" fill="steelblue" filter="url(#l)"/>
    <rect x="75" y="20" width="60" height="60" fill="olive" filter="url(#t)"/>
    <rect x="150" y="20" width="45" height="60" filter="url(#i)"/>
  </svg>`,
  'mix-blend-mode and isolation': `<svg ${NS} width="200" height="100">
    <rect width="200" height="100" fill="#3a7"/>
    <g style="isolation:isolate">
      <circle cx="40" cy="50" r="30" fill="red" style="mix-blend-mode:multiply"/>
      <circle cx="70" cy="50" r="30" fill="blue" style="mix-blend-mode:screen"/>
    </g>
    <circle cx="120" cy="50" r="30" fill="yellow" style="mix-blend-mode:difference"/>
    <circle cx="165" cy="50" r="30" fill="#f0a" style="mix-blend-mode:luminosity"/>
  </svg>`,
  'transform-origin, context paints and image data': `<svg ${NS} width="200" height="100">
    <rect x="20" y="20" width="40" height="40" fill="teal" transform="rotate(30)" transform-origin="40 40"/>
    <defs><path id="p" d="M0 0 L20 10 L0 20z" fill="context-stroke" stroke="context-fill" stroke-width="2"/></defs>
    <use href="#p" x="80" y="10" fill="gold" stroke="navy"/>
    <ellipse cx="50%" cy="80%" rx="10%" ry="10%" fill="purple"/>
    <image x="140" y="20" width="50" height="50" href="data:image/svg+xml;base64,${Buffer.from(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><circle cx="5" cy="5" r="4" fill="crimson"/></svg>`).toString('base64')}"/>
  </svg>`,
}

for (const [name, svg] of Object.entries(shapes)) {
  test(`renders like upstream: ${name}`, () => {
    const want = outcome(upstream, svg)
    const got = outcome(zig, svg)
    assert.equal(got.message, want.message)
    assert.deepEqual([got.width, got.height], [want.width, want.height])
    const { differ, mean } = pixelDiff(want.pixels, got.pixels)
    if (process.env.SVG_DIFF) console.log(name, `${(differ * 100).toFixed(3)}%`, mean.toFixed(3))
    assert.ok(differ <= 0.005, `${(differ * 100).toFixed(3)}% of the pixels differ (limit 0.5%)`)
    assert.ok(mean < 1.0, `mean difference ${mean.toFixed(3)} (limit 1.0)`)
  })
}

// Text: the same layout as usvg (HarfBuzz shaping, fontdb's font matching
// and fallback, the same metrics), so with the same fonts both draw the
// same glyphs in the same places. The system's fonts are used on both
// sides (FONTCONFIG_FILE picks others on Linux); without any, upstream
// draws no text and the case is skipped. Same limits as for the shapes.
// (WebAssembly: there are no system fonts, so no text, as with upstream's
// wasm build.)
const texts = {
  'text: basic': `<svg ${NS} width="200" height="60"><text x="10" y="40" font-family="sans-serif" font-size="30">Hello SVG</text></svg>`,
  'text: kerning and ligatures': `<svg ${NS} width="240" height="60"><text x="10" y="40" font-family="serif" font-size="32">AVATAR office</text></svg>`,
  'text: anchor, spacing and textLength': `<svg ${NS} width="240" height="120" font-family="sans-serif" font-size="18">
    <text x="120" y="30" text-anchor="middle" letter-spacing="3">Centered text</text>
    <text x="230" y="60" text-anchor="end" word-spacing="12">to the end</text>
    <text x="10" y="95" textLength="200" lengthAdjust="spacingAndGlyphs">Stretched</text></svg>`,
  'text: tspan positions and rotate': `<svg ${NS} width="240" height="100" font-family="sans-serif" font-size="20">
    <text x="10 30 50" y="40" rotate="0 20 -20 10">Positions<tspan dy="20" fill="red" font-weight="bold">bold</tspan><tspan dx="10" font-style="italic">it</tspan></text></svg>`,
  'text: textPath': `<svg ${NS} width="240" height="140"><path id="p" d="M20 120 Q120 0 220 120" fill="none"/>
    <text font-family="sans-serif" font-size="18"><textPath href="#p" startOffset="10%">Text along a curved path</textPath></text></svg>`,
  'text: decoration and baseline shift': `<svg ${NS} width="240" height="80" font-family="serif" font-size="22">
    <text x="10" y="45" text-decoration="underline">Under<tspan text-decoration="line-through" fill="blue">struck</tspan>x<tspan baseline-shift="super" font-size="14">2</tspan>y<tspan baseline-shift="sub">i</tspan></text></svg>`,
  'text: vertical writing': `<svg ${NS} width="60" height="220"><text x="30" y="10" writing-mode="tb" font-family="sans-serif" font-size="20">Vertical</text></svg>`,
  'text: bidi and Arabic': `<svg ${NS} width="240" height="60"><text x="10" y="40" font-family="sans-serif" font-size="22">abc שלום مرحبا 123</text></svg>`,
  'text: tref, font shorthand and small caps': `<svg ${NS} width="240" height="90"><defs><text id="t">Referenced</text></defs>
    <text x="10" y="35" style="font: italic bold 22px serif"><tref href="#t"/></text>
    <text x="10" y="75" font-family="sans-serif" font-size="22" font-variant="small-caps">Small Caps</text></svg>`,
  'text: whitespace and xml:space': `<svg ${NS} width="240" height="80" font-family="sans-serif" font-size="18">
    <text x="10" y="30">  many    spaces <tspan>  inside  </tspan> end </text>
    <text x="10" y="60" xml:space="preserve">  kept    spaces </text></svg>`,
  'text: gradient, stroke and paint-order': `<svg ${NS} width="240" height="70"><linearGradient id="g"><stop offset="0" stop-color="red"/><stop offset="1" stop-color="blue"/></linearGradient>
    <text x="10" y="50" font-family="sans-serif" font-size="44" font-weight="bold" fill="url(#g)" stroke="black" stroke-width="1.5" paint-order="stroke">Paint</text></svg>`,
  'text: clip path': `<svg ${NS} width="200" height="80"><clipPath id="c"><text x="10" y="60" font-family="sans-serif" font-size="60" font-weight="bold">CLIP</text></clipPath>
    <rect width="200" height="80" fill="teal" clip-path="url(#c)"/></svg>`,
}

for (const [name, svg] of Object.entries(texts)) {
  test(`renders like upstream: ${name}`, { skip: zig.__napiBindingTarget !== 'native' && 'no system fonts on WebAssembly' }, (t) => {
    const want = outcome(upstream, svg)
    const got = outcome(zig, svg)
    assert.equal(got.message, want.message)
    assert.deepEqual([got.width, got.height], [want.width, want.height])
    if (!want.pixels.some((v, i) => i % 4 === 3 && v !== 0)) return t.skip('no fonts installed (upstream drew no text either)')
    const { differ, mean } = pixelDiff(want.pixels, got.pixels)
    if (process.env.SVG_DIFF) console.log(name, `${(differ * 100).toFixed(3)}%`, mean.toFixed(3))
    assert.ok(differ <= 0.005, `${(differ * 100).toFixed(3)}% of the pixels differ (limit 0.5%)`)
    assert.ok(mean < 1.0, `mean difference ${mean.toFixed(3)} (limit 1.0)`)
  })
}
