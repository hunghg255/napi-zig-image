---
layout: page
sidebar: false
title: napi-zig-image
titleTemplate: Xử lý ảnh bằng Zig cho Node.js, Bun, Deno và trình duyệt
---

<Landing>
<template #code>

```diff
- import { Transformer, ResizeFilterType } from '@napi-rs/image'
+ import { Transformer, ResizeFilterType } from '@hunghg255/napi-zig-image'

const webp = await new Transformer(input)
  .rotate()                       // xoay theo EXIF orientation
  .resize(450, null, ResizeFilterType.Lanczos3)
  .webp(75)
```

</template>
<template #browser>

```js
// worker.js, một module worker của trang cross-origin isolated
import { Buffer } from 'buffer'
globalThis.Buffer = Buffer
const { Transformer } = await import('@hunghg255/napi-zig-image')

const png = await Transformer.fromSvg(svgText, '#fff').png()
const avif = await new Transformer(bytes).resize(800).avif({ quality: 60 })
```

</template>
</Landing>
