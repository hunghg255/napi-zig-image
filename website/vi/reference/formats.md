# Định dạng

`new Transformer(bytes)` nhận diện định dạng từ dữ liệu. "Đọc" nghĩa là giải
mã được; "ghi" nghĩa là có phương thức xuất mã hoá ra định dạng đó.

| Định dạng | Đọc | Ghi | Phương thức xuất | Engine | Ghi chú |
| --- | :---: | :---: | --- | --- | --- |
| PNG | có | có | `png()`, `losslessCompressPng()`, `pngQuantize()` | codec Zig + libdeflate; port oxipng và bộ lượng tử hoá | Mọi kiểu màu và độ sâu bit, interlaced, `tRNS`. |
| JPEG | có | có | `jpeg()`, `compressJpeg()` | mozjpeg | SIMD NASM / Neon ở bản native. |
| WebP | có | có | `webp()`, `webpLossless()` | libwebp | Lossy, lossless, alpha. |
| AVIF | có | có | `avif()` | libavif + libaom | |
| JPEG XL | có | | | libjxl + skcms | Khung đầu tiên, đúng chiều, trong sRGB; tone map PQ / HLG như upstream. |
| HEIC | có | có | `heic()` | ImageIO (macOS), WIC (Windows) | Nền tảng khác và WebAssembly báo lỗi với thông điệp của upstream. |
| TIFF | có | có | `tiff()` | port Zig của crate `tiff` | Strip, tile, planar; không nén, LZW, PackBits, Deflate, JPEG, CCITT G4; predictor; xám 1/8/16, RGB(A) 8/16/32F, CMYK. Ghi không nén. |
| SVG | có | | `Transformer.fromSvg()` | front end Zig + lunasvg + plutovg | Cả svgz. WebAssembly không vẽ chữ. Xem [SVG](../guide/differences#svg). |
| BMP | có | có | `bmp()` | port Zig của image-rs | 1-32 bit, bitfields, RLE4/8. |
| ICO | có | có | `ico()` | port Zig của image-rs | Mục PNG và BMP; ghi một mục PNG, tối đa 256×256. |
| PNM | có | có | `pnm()` | port Zig của image-rs | P1-P7; ghi PAM. |
| TGA | | có | `tga()` | Zig | image-rs không nhận diện TGA đầu vào, upstream cũng vậy. |
| DDS | có | | | port Zig của image-rs | DXT1, DXT3, DXT5. |
| HDR | có | | | port Zig của image-rs | Radiance RGBE, thành RGB float 32-bit. |
| RGBA thô | có | có | `Transformer.fromRgbaPixels()`, `rawPixels()` | | |

Những định dạng sau báo lỗi với thông điệp của upstream, như
`@napi-rs/image`: đầu vào GIF, OpenEXR, Farbfeld và QOI, và `farbfeld()`.
Trong trình duyệt, hãy giải mã chúng bằng `createImageBitmap()` và canvas,
rồi đưa điểm ảnh vào `Transformer.fromRgbaPixels()`; [demo](../demo) làm như
vậy với GIF.

## Kiểu màu

Encoder nhận kiểu màu mà image-rs đưa cho. PNG, ICO và PNM không có dạng
float 32-bit, nên ảnh HDR hoặc TIFF float hãy xuất ra WebP, JPEG hoặc AVIF
(các encoder này tự chuyển đổi), hoặc TIFF.

## Trong WebAssembly

Mọi định dạng ở trên đều chạy trong bản `wasm32-wasi-threads`, trừ HEIC
(không có codec hệ điều hành) và chữ trong SVG (không có font). Xem
[hướng dẫn WebAssembly](../guide/webassembly#native-differences).
