# Hàm tối ưu

Ba hàm làm nhỏ một file đã mã hoá. Mỗi hàm có dạng async, trả về
`Promise<Buffer>`, chạy trên một worker thread và nhận `AbortSignal` ở cuối,
và dạng `*Sync`.

```ts
import { losslessCompressPng, pngQuantize, compressJpeg } from '@hunghg255/napi-zig-image'
```

## `losslessCompressPng`

```ts
losslessCompressPng(input: Uint8Array, options?: PNGLosslessOptions | null, signal?: AbortSignal | null): Promise<Buffer>
losslessCompressPngSync(input: Buffer, options?: PNGLosslessOptions | null): Buffer
```

Nén lại một PNG mà không đổi điểm ảnh nào: port của oxipng 10.2.1 trên
libdeflate, như upstream dùng, với đầu ra giống từng byte. Nó thử các bộ lọc
hàng, giảm độ sâu bit, kiểu màu và palette khi điểm ảnh cho phép, rồi mã hoá
lại dữ liệu ảnh. Bản native dùng nhiều luồng mỗi lần gọi; trong WebAssembly
là một.

| Tuỳ chọn | Mặc định | |
| --- | --- | --- |
| `fixErrors` | `false` | Thử sửa lỗi giải mã thay vì báo lỗi. |
| `force` | `false` | Ghi đầu ra kể cả khi không nhỏ hơn. |
| `filter` | | Các [`PngRowFilter`](./types#pngrowfilter) cần thử. |
| `bitDepthReduction` | `true` | Giảm độ sâu bit khi có thể. |
| `colorTypeReduction` | `true` | Giảm kiểu màu khi có thể. |
| `paletteReduction` | `true` | Bỏ các mục palette không dùng hoặc trùng. |
| `grayscaleReduction` | `true` | Lưu ảnh RGB toàn màu xám thành ảnh xám. |
| `idatRecoding` | `true` | Mã hoá lại dữ liệu ảnh (luôn làm sau khi giảm). |
| `strip` | `false` | Bỏ mọi chunk không thiết yếu. |

```ts
const optimized = await losslessCompressPng(png, { strip: true })
```

## `pngQuantize`

```ts
pngQuantize(input: Uint8Array, options?: PngQuantOptions | null, signal?: AbortSignal | null): Promise<Buffer>
pngQuantizeSync(input: Uint8Array, options?: PngQuantOptions | null): Buffer
```

Giảm một PNG xuống palette tối đa 256 màu, có dithering, rồi nén như
`losslessCompressPng`. Port bộ lượng tử hoá của chính upstream (median cut
trong OkLab, k-means, tinh chỉnh tách / gộp, remap có dithering) với đầu ra
giống từng byte; trên x86-64 nó chạy code AVX2 hoặc AVX-512 khi CPU hỗ trợ.

| Tuỳ chọn | Mặc định | |
| --- | --- | --- |
| `minQuality` | `70` | Báo lỗi thay vì xuống dưới chất lượng này (0-100). |
| `maxQuality` | `99` | Chất lượng nhắm tới; quyết định kích thước palette. |
| `speed` | `5` | 1-10: nhanh hơn thì chất lượng thấp hơn. |
| `posterization` | | Số bit thấp bỏ qua, cho palette 15-bit hoặc VGA. |
| `colors` | | Kích thước palette chính xác, 1-256, thay cho kích thước do `maxQuality` quyết định. |
| `mergeDown` | `false` | Gộp các mục gần trùng khi chất lượng còn trên `minQuality + 2`. |
| `useZopfli` | `false` | Không có: zopfli không được build vào (upstream cần một cargo feature); `true` là lỗi. |

```ts
const small = await pngQuantize(png, { maxQuality: 80, speed: 4 })
```

## `compressJpeg`

```ts
compressJpeg(input: Uint8Array, options?: JpegCompressOptions | null, signal?: AbortSignal | null): Promise<Buffer>
compressJpegSync(input: Uint8Array, options?: JpegCompressOptions | null): Buffer
```

Không có quality (hoặc quality 100) thì là chuyển mã lossless bằng mozjpeg:
cùng ảnh, với bảng Huffman tối ưu hơn và scan progressive, giống từng byte
với upstream. Với quality dưới 100 thì mã hoá lại, ở đây bằng profile nén tối
đa của mozjpeg với trellis quantisation (upstream: encoder baseline của
image-rs), cho file nhỏ hơn khoảng 36% ở quality 75.

| Tuỳ chọn | Mặc định | |
| --- | --- | --- |
| `quality` | `100` | Dưới 100 thì mã hoá lại ở chất lượng này. |
| `optimizeScans` | `true` | Tối ưu scan của mozjpeg: file progressive nhỏ hơn. |

```ts
const lossless = await compressJpeg(jpeg)
const lossy = await compressJpeg(jpeg, { quality: 75 })
```

## Thời gian

Trên ảnh PNG mẫu 1024×681 (và bản JPEG của nó), so với @napi-rs/image và các
phép tương đương gần nhất của sharp; xem [Benchmark](../benchmarks#optimizers).

<BenchChart set="optimizers" />
