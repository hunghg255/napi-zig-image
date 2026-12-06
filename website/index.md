---
layout: page
sidebar: false
title: napi-zig-image
titleTemplate: Image processing in Zig for Node.js, Bun, Deno and browsers
---

<Landing>
<template #code>

```diff
- import { Transformer, ResizeFilterType } from '@napi-rs/image'
+ import { Transformer, ResizeFilterType } from '@hunghg255/napi-zig-image'

const webp = await new Transformer(input)
  .rotate()                       // apply the EXIF orientation
  .resize(450, null, ResizeFilterType.Lanczos3)
  .webp(75)
```

</template>
<template #browser>

```js
// worker.js, a module worker of a cross-origin isolated page
import { Buffer } from 'buffer'
globalThis.Buffer = Buffer
const { Transformer } = await import('@hunghg255/napi-zig-image')

const png = await Transformer.fromSvg(svgText, '#fff').png()
const avif = await new Transformer(bytes).resize(800).avif({ quality: 60 })
```

</template>
</Landing>
