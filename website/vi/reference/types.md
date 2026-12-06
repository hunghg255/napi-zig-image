# Enum & kiểu tuỳ chọn

Mọi enum là `enum` TypeScript thật do package export, với cùng giá trị số
như `@napi-rs/image`.

```ts
import { ResizeFilterType, ResizeFit, ChromaSubsampling } from '@hunghg255/napi-zig-image'
```

## Tuỳ chọn

### `ResizeOptions`

Cho `resize()`. Không có `height` thì chiều cao theo tỉ lệ ảnh.

```ts
interface ResizeOptions {
  width: number
  height?: number
  filter?: ResizeFilterType // mặc định Lanczos3
  fit?: ResizeFit           // mặc định Cover
}
```

### `FastResizeOptions`

Cho `fastResize()`.

```ts
interface FastResizeOptions {
  width: number
  height?: number
  filter?: FastResizeFilter // mặc định Lanczos3
  fit?: ResizeFit           // mặc định Cover
}
```

### `PngEncodeOptions`

Cho `png()`.

```ts
interface PngEncodeOptions {
  compressionType?: CompressionType // mặc định Default
  filterType?: FilterType           // mặc định NoFilter
}
```

### `AvifConfig`

Cho `avif()`.

| Trường | Mặc định | |
| --- | --- | --- |
| `quality` | `80` | 0-100; 100 là lossless. |
| `alphaQuality` | `90` | 0-100, cho kênh alpha. |
| `speed` | `5` | 1 (chậm, nhỏ) đến 10 (nhanh). |
| `threads` | | Số luồng encoder; 0 là theo số nhân. Một luồng mỗi lần gọi trong WebAssembly. |
| `chromaSubsampling` | `Yuv444` | Một [`ChromaSubsampling`](#chromasubsampling). |

### `HeicConfig`

Cho `heic()`, trên macOS (ImageIO) và Windows (WIC).

| Trường | Mặc định | |
| --- | --- | --- |
| `quality` | `80` | 0-100. macOS giới hạn chất lượng nén ở 0,9: ImageIO không có HEIC lossless. |
| `bitDepth` | theo ảnh gốc | 8 hoặc 10. Windows chỉ mã hoá 8-bit và từ chối 10. |

### `CompositeOptions`

Cho `composite()`.

| Trường | Mặc định | |
| --- | --- | --- |
| `left`, `top` | | Toạ độ theo điểm ảnh; truyền cả hai hoặc không cái nào. Được ưu tiên hơn `gravity`. |
| `gravity` | `Center` | Điểm neo [`Gravity`](#gravity), dùng khi không có toạ độ. |
| `blend` | `Over` | Một [`BlendMode`](#blendmode). |
| `tile` | `false` | Lặp ảnh phủ trên toàn bộ ảnh nền. |
| `opacity` | `1` | Nhân alpha của ảnh phủ (0-1). |

### `PNGLosslessOptions`, `PngQuantOptions`, `JpegCompressOptions`

Tuỳ chọn của các hàm tối ưu: xem [Hàm tối ưu](./optimizers).

### `Metadata`

Giá trị `metadata()` trả về.

```ts
interface Metadata {
  width: number
  height: number
  format: string                // 'png', 'jpeg', 'webp', 'avif', 'jxl', 'tiff', 'svg', ...
  colorType: JsColorType
  orientation?: number          // với metadata(true), từ EXIF
  exif?: Record<string, string> // với metadata(true)
}
```

## Enum

### `ResizeFilterType`

Các bộ lọc của `resize()` (image-rs).

| Tên | Giá trị | |
| --- | ---: | --- |
| `Nearest` | 0 | Điểm gần nhất. |
| `Triangle` | 1 | Tuyến tính. |
| `CatmullRom` | 2 | Bậc ba. |
| `Gaussian` | 3 | Gauss. |
| `Lanczos3` | 4 | Lanczos với cửa sổ 3. |

### `FastResizeFilter`

Các bộ lọc của `fastResize()` (fast_image_resize).

| Tên | Giá trị | |
| --- | ---: | --- |
| `Box` | 0 | Mỗi điểm ảnh nguồn góp cùng trọng số; như điểm gần nhất khi phóng to. |
| `Bilinear` | 1 | Nội suy tuyến tính. |
| `Hamming` | 2 | Nhanh như Bilinear, chất lượng thu nhỏ gần bằng bicubic. |
| `CatmullRom` | 3 | Bicubic Catmull-Rom. |
| `Mitchell` | 4 | Bicubic Mitchell–Netravali. |
| `Lanczos3` | 5 | Lanczos với cửa sổ 3. |

### `ResizeFit`

| Tên | Giá trị | |
| --- | ---: | --- |
| `Cover` | 0 | Giữ tỉ lệ và phủ kín cả hai chiều, cắt phần thừa (bên phải và dưới, như upstream). |
| `Fill` | 1 | Kéo giãn theo cả hai chiều. |
| `Inside` | 2 | Giữ tỉ lệ và nằm gọn trong cả hai chiều. |

### `Orientation`

Các hướng EXIF, cho `rotate()`.

| Tên | Giá trị |
| --- | ---: |
| `Horizontal` | 1 |
| `MirrorHorizontal` | 2 |
| `Rotate180` | 3 |
| `MirrorVertical` | 4 |
| `MirrorHorizontalAndRotate270Cw` | 5 |
| `Rotate90Cw` | 6 |
| `MirrorHorizontalAndRotate90Cw` | 7 |
| `Rotate270Cw` | 8 |

### `ChromaSubsampling`

| Tên | Giá trị | |
| --- | ---: | --- |
| `Yuv444` | 0 | Không subsampling. |
| `Yuv422` | 1 | Nửa độ phân giải chroma theo chiều ngang. |
| `Yuv420` | 2 | Nửa độ phân giải chroma theo cả hai chiều. |
| `Yuv400` | 3 | Chỉ luma: ảnh xám. |

### `CompressionType`

Cho `png()`.

| Tên | Giá trị |
| --- | ---: |
| `Default` | 0 |
| `Fast` | 1 |
| `Best` | 2 |

### `FilterType`

Bộ lọc hàng của `png()`.

| Tên | Giá trị | |
| --- | ---: | --- |
| `NoFilter` | 0 | |
| `Sub` | 1 | Từ điểm ảnh trước. |
| `Up` | 2 | Từ hàng phía trên. |
| `Avg` | 3 | Từ trung bình điểm bên trái và phía trên. |
| `Paeth` | 4 | Từ các điểm bên trái, phía trên và trên-trái. |
| `Adaptive` | 5 | Chọn một bộ lọc cho mỗi hàng. |

### `PngRowFilter`

Các bộ lọc mà `losslessCompressPng()` có thể thử.

| Tên | Giá trị |
| --- | ---: |
| `None` | 0 |
| `Sub` | 1 |
| `Up` | 2 |
| `Average` | 3 |
| `Paeth` | 4 |

### `JsColorType`

`Metadata.colorType`.

| Tên | Giá trị | | Tên | Giá trị |
| --- | ---: | --- | --- | ---: |
| `L8` | 0 | | `La16` | 5 |
| `La8` | 1 | | `Rgb16` | 6 |
| `Rgb8` | 2 | | `Rgba16` | 7 |
| `Rgba8` | 3 | | `Rgb32F` | 8 |
| `L16` | 4 | | `Rgba32F` | 9 |

### `Gravity`

Nơi `composite()` neo ảnh phủ.

| Tên | Giá trị | | Tên | Giá trị |
| --- | ---: | --- | --- | ---: |
| `Center` | 0 | | `South` | 5 |
| `North` | 1 | | `SouthWest` | 6 |
| `NorthEast` | 2 | | `West` | 7 |
| `East` | 3 | | `NorthWest` | 8 |
| `SouthEast` | 4 | | | |

### `BlendMode`

Các toán tử Porter-Duff và các blend mode tách được của W3C, như sharp.

| Giá trị | Tên | | Giá trị | Tên |
| ---: | --- | --- | ---: | --- |
| 0 | `Over` (mặc định) | | 13 | `Saturate` |
| 1 | `Clear` | | 14 | `Multiply` |
| 2 | `Source` | | 15 | `Screen` |
| 3 | `In` | | 16 | `Overlay` |
| 4 | `Out` | | 17 | `Darken` |
| 5 | `Atop` | | 18 | `Lighten` |
| 6 | `Dest` | | 19 | `ColorDodge` |
| 7 | `DestOver` | | 20 | `ColorBurn` |
| 8 | `DestIn` | | 21 | `HardLight` |
| 9 | `DestOut` | | 22 | `SoftLight` |
| 10 | `DestAtop` | | 23 | `Difference` |
| 11 | `Xor` | | 24 | `Exclusion` |
| 12 | `Add` | | | |
