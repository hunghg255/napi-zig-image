# WebAssembly & trình duyệt

`@hunghg255/napi-zig-image-wasm32-wasi-threads` là toàn bộ thư viện biên dịch sang
WebAssembly có luồng (bộ nhớ dùng chung và wasi-threads, như bản
`wasm32-wasip1-threads` của upstream), chạy bằng
[emnapi](https://github.com/toyobayashi/emnapi). Nó có mọi codec và phép
xử lý của bản native, với đầu ra giống từng byte.

## Node.js, Bun và Deno

`index.js` tải nó khi không có binary native phù hợp, hoặc tải trước với
`NAPI_ZIG_IMAGE_FORCE_WASI=1` (biến `NAPI_RS_FORCE_WASI` của upstream cũng
dùng được; `=error` thì không tải gì khác). Code của bạn không đổi; chỉ có
`__napiBindingTarget` đọc ra `'wasm32-wasi'` thay vì `'native'`.

```sh
npm i @hunghg255/napi-zig-image @hunghg255/napi-zig-image-wasm32-wasi-threads
NAPI_ZIG_IMAGE_FORCE_WASI=error node app.mjs
```

## Trình duyệt

`import { Transformer } from '@hunghg255/napi-zig-image'` trỏ đến `browser.mjs` (điều
kiện `"browser"`), file này khởi tạo module wasm ngay khi import. Cần ba
điều:

1. **Trang cross-origin isolated.** Các luồng dùng chung một
   `WebAssembly.Memory`, tức là một `SharedArrayBuffer`, và trình duyệt chỉ
   cho phép khi trang được phục vụ với

   ```http
   Cross-Origin-Opener-Policy: same-origin
   Cross-Origin-Embedder-Policy: require-corp
   ```

2. **Một module Worker.** Các phương thức async chạy trên luồng wasm (Web
   Worker), và luồng chính của trang không được phép chặn để chờ chúng.
   Hãy import package trong một worker và gửi dữ liệu cho nó.

3. **Một `Buffer` trên `globalThis`**, gán trước khi import: các encoder
   trả về Buffer, mà emnapi tạo bằng `globalThis.Buffer`. Package
   [`buffer`](https://www.npmjs.com/package/buffer) làm được việc này, như
   README của upstream hướng dẫn.

```js
// main.js
const worker = new Worker(new URL('./image-worker.js', import.meta.url), { type: 'module' })
worker.postMessage(await file.arrayBuffer())
worker.onmessage = ({ data }) => {
  img.src = URL.createObjectURL(new Blob([data], { type: 'image/webp' }))
}
```

```js
// image-worker.js
import { Buffer } from 'buffer'
globalThis.Buffer = Buffer
// Import động, để nó chạy sau dòng trên.
const { Transformer, ResizeFilterType } = await import('@hunghg255/napi-zig-image')

self.onmessage = async ({ data }) => {
  const webp = await new Transformer(new Uint8Array(data))
    .resize(800, null, ResizeFilterType.Lanczos3)
    .webp(80)
  // Một bản sao trong ArrayBuffer riêng, có thể transfer.
  const bytes = new Uint8Array(webp)
  self.postMessage(bytes.buffer, [bytes.buffer])
}
```

::: tip Buffer không cần package
emnapi chỉ gọi `Buffer.from` và kiểm tra `instanceof`, nên vài dòng là đủ
nếu bạn không muốn bundle `buffer`:

```js
globalThis.Buffer ??= class Buffer extends Uint8Array {
  static from(value, offset, length) {
    return ArrayBuffer.isView(value) ? new Buffer(value) : new Buffer(value, offset, length)
  }
  static isBuffer(value) {
    return value instanceof Buffer
  }
}
```
:::

### Bundler

Loader tìm file `.wasm` và worker của luồng bằng
`new URL('./…', import.meta.url)`, mẫu mà Vite và webpack nhận ra: chúng
tự chép hai file và viết lại URL, không cần cấu hình. esbuild và Rollup để
nguyên các URL đó; cho chúng, package có
`@hunghg255/napi-zig-image/wasm32-wasi-threads/load` (một hàm `load()` nhận URL),
`/wasm` (module, import như asset) và `/worker` (worker của luồng, bundle
thành một entry point riêng). Xem hướng dẫn WebAssembly của napi-zig để
biết chi tiết.

Khi phát triển, Vite cũng cần các header:

```js
// vite.config.js
export default {
  server: {
    headers: {
      'Cross-Origin-Opener-Policy': 'same-origin',
      'Cross-Origin-Embedder-Policy': 'require-corp',
    },
  },
  worker: { format: 'es' },
}
```

### Host không đặt được header

GitHub Pages và nhiều host tĩnh khác không gửi được header COOP / COEP.
[coi-serviceworker](https://github.com/gzuidhof/coi-serviceworker) lấp chỗ
trống: một script nhỏ tự đăng ký thành service worker, thêm hai header vào
mọi response, và tải lại trang một lần. Site này làm đúng như vậy cho
[demo](../demo): nó phục vụ `coi-serviceworker.js` từ gốc site và thêm nó
vào trang khi `crossOriginIsolated` là false.

```html
<!-- phục vụ từ gốc site, để nó điều khiển mọi trang -->
<script src="/coi-serviceworker.js"></script>
```

Với `require-corp`, mọi tài nguyên khác origin của trang (font, ảnh, script
từ CDN) phải gửi `Cross-Origin-Resource-Policy` hoặc header CORS. Tự host
chúng là cách đơn giản nhất.

## Khác gì so với bản native {#native-differences}

- **HEIC** báo lỗi với thông điệp của upstream ("only supported on macOS
  and Windows"), như bản wasm của upstream: không có codec của hệ điều hành.
- **Chữ trong SVG** không được vẽ: không có font hệ thống (bản wasm của
  upstream cũng vậy). Phần tử `<image>` trỏ tới đường dẫn file bị bỏ qua:
  module không được cấp thư mục nào.
- `resize()` với Lanczos3 có thể lệch 1 mức so với bản native: `sin` và
  `cos` đến từ wasi-libc (musl) thay vì glibc. Bản wasm của upstream cũng
  lệch so với bản native của nó y như vậy, và không lệch chút nào so với
  bản này.
- `losslessCompressPng()`, `pngQuantize()` và mã hoá AVIF dùng một luồng
  cho mỗi lần gọi (một luồng wasm là một JS worker); các lần gọi đồng thời
  chạy trên nhóm 4 luồng.
- `compressJpeg`, `losslessCompressPng` và `pngQuantize` đều chạy được;
  upstream bỏ qua các test của chúng trên wasm.

`npm run test:wasm` chạy toàn bộ bộ test với bản WebAssembly: 333 test đều
qua.

## Kích thước, tốc độ và hỗ trợ

Module nặng khoảng 8,8 MB (2,6 MB khi gzip); của upstream là 12,2 MB
(4,2 MB). Nó được build với SIMD128 (libwebp, Highway / libjxl và các kernel
`@Vector` của Zig) và đề xuất exception-handling (setjmp / longjmp trong
libjpeg, libaom và bộ raster của FreeType), mà mọi engine hỗ trợ luồng wasm
đều có: Node.js 22+, Chrome 95+, Firefox 100+, Safari 16.4+. Bộ nhớ của nó
tăng được tới 4 GiB.

Mỗi `Transformer` báo cho JS engine biết nó đang giữ bao nhiêu bộ nhớ đó
(dữ liệu đầu vào, pixel đã giải mã và các overlay), mỗi `Buffer` trả về
cũng vậy (nó là một view vào bộ nhớ của module), để bộ thu gom rác thu hồi
chúng kịp lúc. `napi_adjust_external_memory` của emnapi chỉ đếm số byte
đó, nên con số này được phản chiếu bằng các `ArrayBuffer` 32 MiB không bao
giờ được chạm tới, thứ mà engine có đếm (chúng chiếm không gian địa chỉ,
không chiếm RSS). Một vòng lặp chạy lâu như
`await Transformer.fromSvg(svg).rawPixels()` trước đây dừng với lỗi "Out of
memory" sau khoảng 125 lần gọi (bản wasm của upstream vẫn vậy); giờ nó chạy
tiếp với vài trăm MB. Finalizer chỉ chạy khi event loop quay: một vòng lặp
gọi `*Sync()` mà không bao giờ `await` sẽ giữ mọi `Transformer` nó tạo ra
cho tới khi nhường lượt.

Nó chậm hơn bản native khoảng 2-4 lần, và ngang hoặc nhanh hơn bản wasm
của upstream; xem
[benchmark WebAssembly](../benchmarks#webassembly).
