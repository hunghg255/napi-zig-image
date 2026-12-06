# Transformer

```ts
import { Transformer } from '@hunghg255/napi-zig-image'
```

Một `Transformer` giữ một ảnh và danh sách các phép xử lý. Các phép xử lý
trả về chính Transformer nên xâu chuỗi được, và chạy khi gọi một phương thức
xuất. Phương thức xuất đi theo cặp: bản async trả về `Promise<Buffer>` và
chạy trên một worker thread (phần lớn nhận `AbortSignal` ở cuối); bản
`*Sync` trả về `Buffer` trực tiếp.

```ts
const out = await new Transformer(input)
  .rotate()
  .resize({ width: 400, filter: ResizeFilterType.Lanczos3 })
  .unsharpen(1, 4)
  .webp(80)
```

## Tạo Transformer

### `new Transformer(input)`

```ts
constructor(input: Uint8Array)
```

Một ảnh đã mã hoá: PNG, JPEG, WebP, AVIF, JPEG XL, TIFF, BMP, ICO, PNM, DDS,
Radiance HDR, và HEIC trên macOS và Windows. Định dạng được nhận diện từ dữ
liệu. Việc giải mã diễn ra khi phương thức xuất chạy, nên file hỏng sẽ báo
lỗi ở đó.

### `Transformer.fromSvg(input, background?)`

```ts
static fromSvg(input: string | Uint8Array, background?: string | null): Transformer
```

Raster hoá một SVG (hoặc svgz nén gzip) ở kích thước của chính nó, nhân với
luỹ thừa của hai nhỏ nhất để rộng hoặc cao ít nhất 1000 px, như upstream.
`background` là một màu CSS bất kỳ, như `'rgba(255, 255, 255, .8)'`; không
có thì nền trong suốt. `metadata()` báo định dạng là `"svg"`.

### `Transformer.fromRgbaPixels(input, width, height)`

```ts
static fromRgbaPixels(input: Uint8Array | Uint8ClampedArray, width: number, height: number): Transformer
```

RGBA 8-bit thẳng (không premultiply), `width * height * 4` byte: `ImageData.data`
của canvas, hoặc đầu ra của `rawPixels()`.

## Đọc

### `metadata(withExif?, signal?)` / `metadataSync(withExif?)`

```ts
metadata(withExif?: boolean | null, signal?: AbortSignal | null): Promise<Metadata>
```

Chiều rộng, chiều cao, định dạng và [kiểu màu](./types#jscolortype) của ảnh,
và với `withExif` thì cả các thẻ EXIF và orientation. Xem
[`Metadata`](./types#metadata).

### `rawPixels(signal?)` / `rawPixelsSync()`

Điểm ảnh đã giải mã, sau các phép xử lý, theo thứ tự byte của máy, ở kiểu
màu của chính ảnh (RGBA8 với phần lớn đầu vào).

## Phép xử lý

| Phương thức | Tác dụng |
| --- | --- |
| `rotate(orientation?)` | Áp dụng EXIF orientation; truyền một [`Orientation`](./types#orientation) để ghi đè. |
| `resize(width, height?, filter?, fit?)` | Đổi kích thước bằng bộ lọc của image-rs. Không có `height` thì giữ tỉ lệ. Cũng nhận object [`ResizeOptions`](./types#resizeoptions). Mặc định: `Lanczos3`, `ResizeFit.Cover`. |
| `fastResize(options)` | Đổi kích thước bằng tích chập SIMD của fast_image_resize. [`FastResizeOptions`](./types#fastresizeoptions): `width`, `height?`, `filter?` (mặc định `Lanczos3`), `fit?`. |
| `crop(x, y, width, height)` | Cắt lấy hình chữ nhật. |
| `blur(sigma)` | Làm mờ Gauss; `sigma` là độ mạnh. |
| `unsharpen(sigma, threshold)` | Unsharp mask: làm mờ theo `sigma`, làm nét nơi chênh lệch vượt `threshold`. |
| `filter3x3(kernel)` | Tích chập với kernel 3×3 gồm 9 số. |
| `grayscale()` | Chuyển sang ảnh xám (giữ alpha nếu có). |
| `invert()` | Đảo màu. |
| `adjustContrast(contrast)` | Âm thì giảm tương phản, dương thì tăng. |
| `brighten(brightness)` | Cộng vào mỗi kênh; âm thì tối đi. |
| `huerotate(degrees)` | Xoay sắc độ, như `hue-rotate()` của CSS. |
| `opacity(factor)` | Nhân alpha với `factor` (0 đến 1), thêm kênh alpha nếu cần. |
| `overlay(onTop, x, y)` | Vẽ một ảnh đã mã hoá lên trên tại (x, y), kiểu source-over. |
| `composite(onTop, options?)` | Ghép một ảnh đã mã hoá với [blend mode](./types#blendmode), [gravity](./types#gravity) hoặc toạ độ, lát gạch và độ mờ, như sharp. Xem [`CompositeOptions`](./types#compositeoptions). |

::: warning Thứ tự và lặp lại
Như @napi-rs/image, Transformer ghi nhận mỗi phép xử lý một lần (gọi lại sẽ
thay tham số) và áp dụng chúng theo thứ tự cố định, bất kể thứ tự gọi:

`rotate` → `resize` → `fastResize` → `grayscale` → `invert` →
`adjustContrast` → `blur` → `unsharpen` → `filter3x3` → `brighten` →
`huerotate` → `opacity` → `crop` → `overlay` / `composite` (hai phép này
thêm một lớp mỗi lần gọi, theo thứ tự gọi)

Vì vậy `crop()` cắt từ ảnh đã resize. Muốn cắt trước, hãy cắt trong một
Transformer, mã hoá lossless (`rawPixels()` và `fromRgbaPixels()`, hoặc
`png()`), rồi resize trong Transformer thứ hai.
:::

```ts
// Watermark ở góc dưới phải, độ mờ 60%.
const marked = await new Transformer(photo)
  .composite(logoPng, { gravity: Gravity.SouthEast, opacity: 0.6 })
  .jpeg(85)
```

`composite()` làm việc ở độ sâu màu của ảnh nền (8-bit, 16-bit hoặc float
32-bit) và giữ kiểu màu của nó, nên ảnh nền không trong suốt sẽ không có
thêm kênh alpha. Ảnh phủ phải cùng kích thước hoặc nhỏ hơn ảnh nền; `left`
và `top` phải đi cùng nhau.

## Mã hoá

| Async | Sync | Đầu ra |
| --- | --- | --- |
| `png(options?, signal?)` | `pngSync(options?)` | PNG. [`PngEncodeOptions`](./types#pngencodeoptions): `compressionType`, `filterType`. |
| `jpeg(quality?, signal?)` | `jpegSync(quality?)` | JPEG qua mozjpeg; quality 0-100, mặc định 90. |
| `webp(quality?, signal?)` | `webpSync(quality?)` | WebP lossy; quality 0-100. |
| `webpLossless(signal?)` | `webpLosslessSync()` | WebP lossless. |
| `avif(options?, signal?)` | `avifSync(options?)` | AVIF qua libavif và libaom. [`AvifConfig`](./types#avifconfig): `quality`, `alphaQuality`, `speed`, `threads`, `chromaSubsampling`. |
| `heic(options?, signal?)` | `heicSync(options?)` | HEIC qua encoder của hệ điều hành; chỉ macOS và Windows. [`HeicConfig`](./types#heicconfig). |
| `bmp(signal?)` | `bmpSync()` | BMP. |
| `ico(signal?)` | `icoSync()` | ICO với một mục PNG; tối đa 256×256. |
| `tiff(signal?)` | `tiffSync()` | TIFF không nén. |
| `pnm(signal?)` | `pnmSync()` | PAM (PNM P7). |
| `tga(signal?)` | `tgaSync()` | TGA. |
| `farbfeld(signal?)` | `farbfeldSync()` | Báo lỗi, như của upstream. |

Mỗi phương thức trả về một `Buffer` (lớp con của `Uint8Array`). Encoder theo
quy tắc kiểu màu của image-rs: PNG, ICO và PNM không có dạng float 32-bit,
nên ảnh float (HDR, TIFF float) hãy xuất ra WebP, JPEG hoặc AVIF, hoặc
chuyển đổi trước.

```ts
const avif = await new Transformer(input).avif({
  quality: 60,
  speed: 6,
  chromaSubsampling: ChromaSubsampling.Yuv420,
})
```

## Huỷ

Các phương thức async nhận `AbortSignal`. Tác vụ chưa bắt đầu khi signal
kích hoạt sẽ reject với `AbortError`.

```ts
const controller = new AbortController()
setTimeout(() => controller.abort(), 100)
await new Transformer(input).avif(null, controller.signal)
```
