# Bắt đầu

napi-zig-image giải mã, biến đổi và mã hoá ảnh. API của nó chính là API của
[`@napi-rs/image`](https://github.com/Brooooooklyn/Image) 1.16.0: nếu bạn
đang dùng package đó, chuyển sang chỉ cần đổi dòng import.

## Cài đặt

::: code-group

```sh [npm]
npm i @hunghg255/napi-zig-image
```

```sh [pnpm]
pnpm add @hunghg255/napi-zig-image
```

```sh [yarn]
yarn add @hunghg255/napi-zig-image
```

```sh [bun]
bun add @hunghg255/napi-zig-image
```

:::

Package cài một binary dựng sẵn cho nền tảng của bạn dưới dạng optional
dependency: Linux x64 và arm64 (glibc và musl), macOS x64 và arm64, Windows
x64 và arm64. Nếu không có binary nào phù hợp, nó tải bản WebAssembly,
`@hunghg255/napi-zig-image-wasm32-wasi-threads` (trên nền tảng đó hãy cài package này
một cách tường minh). Cần Node.js 22 trở lên.

## Node.js

```js
import { readFile, writeFile } from 'node:fs/promises'
import { Transformer, ResizeFilterType } from '@hunghg255/napi-zig-image'

const input = await readFile('photo.jpg')

const webp = await new Transformer(input)
  .rotate()                                   // xoay theo EXIF orientation
  .resize(1200, null, ResizeFilterType.Lanczos3)
  .webp(80)

await writeFile('photo.webp', webp)
```

CommonJS cũng vậy:

```js
const { Transformer } = require('@hunghg255/napi-zig-image')
```

### Transformer hoạt động thế nào

`new Transformer(bytes)` nhận một ảnh đã mã hoá (PNG, JPEG, WebP, AVIF,
JPEG XL, TIFF, BMP, ICO, PNM, DDS, HDR; HEIC trên macOS và Windows). Các
phép xử lý (`rotate`, `resize`, `crop`, `blur`, ...) trả về chính
Transformer đó nên có thể xâu chuỗi; chưa có gì chạy cho đến khi gọi một
phương thức xuất: `png()`, `jpeg()`, `webp()`, `avif()`, `rawPixels()` và
các phương thức khác.

Mỗi phương thức xuất có hai dạng:

- **async**, `webp(80)`: trả về `Promise<Buffer>`; việc xử lý chạy trên
  thread pool, ngoài luồng JavaScript. Phần lớn nhận một `AbortSignal` ở
  tham số cuối.
- **sync**, `webpSync(80)`: trả về `Buffer` và chặn cho đến khi xong.

```js
const meta = await new Transformer(input).metadata(true)
// { width: 1024, height: 681, format: 'jpeg', colorType: 2, orientation: 6, exif: {...} }

const controller = new AbortController()
const png = await new Transformer(input).png(null, controller.signal)
```

SVG được raster hoá bằng `Transformer.fromSvg()`, còn điểm ảnh RGBA thô đi
vào qua `Transformer.fromRgbaPixels()`:

```js
const logo = Transformer.fromSvg(svgText, 'rgba(255, 255, 255, 0.8)')
const thumb = await logo.resize(256).png()

const fromCanvas = Transformer.fromRgbaPixels(imageData.data, imageData.width, imageData.height)
```

Các hàm tối ưu là hàm thường, nhận file đã mã hoá:

```js
import { losslessCompressPng, pngQuantize, compressJpeg } from '@hunghg255/napi-zig-image'

const smallerPng = await losslessCompressPng(png)             // oxipng, lossless
const palettePng = await pngQuantize(png, { maxQuality: 80 }) // tối đa 256 màu
const smallerJpeg = await compressJpeg(jpeg)                  // mozjpeg, chuyển mã lossless
```

Xem [tham khảo Transformer](../reference/transformer) và
[các hàm tối ưu](../reference/optimizers) để biết mọi phương thức và tuỳ chọn.

## Bun

Bun tải được addon Node-API, nên code giữ nguyên:

```sh
bun add @hunghg255/napi-zig-image
bun run resize.ts
```

## Deno

Import qua specifier `npm:`. Tải addon native cần quyền FFI (smoke test
trong CI chạy với `-A`):

```ts
import { Transformer } from 'npm:@hunghg255/napi-zig-image'

const input = await Deno.readFile('photo.jpg')
const avif = await new Transformer(input).resize(800).avif({ quality: 60 })
await Deno.writeFile('photo.avif', avif)
```

```sh
deno run --allow-read --allow-write --allow-ffi --allow-env main.ts
```

## Trình duyệt

Trong trình duyệt, `import '@hunghg255/napi-zig-image'` trỏ đến bản WebAssembly (điều
kiện export `"browser"`). Nó cần trang được cross-origin isolated và nên
dùng trong Web Worker; [hướng dẫn WebAssembly](./webassembly) có chi tiết,
và [demo trực tiếp](../demo) chạy nó ngay trên site này.

## Bản build nào đang chạy?

`__napiBindingTarget` cho biết bản đang chạy: `'native'`, hoặc
`'wasm32-wasi'` cho bản WebAssembly đa luồng (tên upstream đặt cho nó).

```js
import { __napiBindingTarget } from '@hunghg255/napi-zig-image'
console.log(__napiBindingTarget) // 'native'
```

| Biến môi trường | Tác dụng |
| --- | --- |
| `NAPI_ZIG_IMAGE_FORCE_WASI=1` | Thử bản WebAssembly trước, rồi đến bản native. |
| `NAPI_ZIG_IMAGE_FORCE_WASI=error` | Chỉ dùng bản WebAssembly; báo lỗi nếu chưa cài. |
| `NAPI_RS_FORCE_WASI` | Tên của upstream cho cùng công tắc này; cũng được đọc. |
| `NZI_SIMD=baseline` hoặc `x86-64-v3` | Giới hạn mức SIMD của các kernel x86-64 (byte đầu ra như nhau ở mọi mức). |

## TypeScript

Package kèm sẵn khai báo kiểu (`index.d.ts`, và `index.d.mts` cho ES
module), giống của upstream: enum là enum thật, tuỳ chọn là interface có
kiểu. Xem [Enum & kiểu tuỳ chọn](../reference/types).
