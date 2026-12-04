# Khác biệt so với @napi-rs/image

API JavaScript là API trong `index.d.ts` của `@napi-rs/image@1.16.0`: cùng
tên lớp và hàm, chữ ký, enum, giá trị mặc định và thông điệp lỗi. Mọi tính
năng của API đó đều đã được port. Dưới đây là những chỗ mà đầu ra, hoặc cách
tạo ra nó, không giống hệt.

## Giống từng byte

- Đầu ra **PNG và WebP**, và mọi phép xử lý điểm ảnh trên đầu vào PNG, trùng
  từng byte với upstream (`unsharpen` lệch tối đa 1 mức). Các điểm kỳ quặc
  của upstream được giữ có chủ đích: fast_image_resize nhân alpha hai lần, và
  `ResizeFit.Cover` cắt ở cạnh phải và dưới.
- `resize()` (bộ lọc của image-rs) và `fastResize()` (phép tích chập dấu
  phẩy tĩnh của fast_image_resize) giống từng byte, ở mọi mức SIMD.
- **`losslessCompressPng()`** (port của oxipng 10.2.1 trên libdeflate),
  **`pngQuantize()`** (port bộ lượng tử hoá của chính upstream) và
  **`compressJpeg()`** khi không có quality (chuyển mã lossless của mozjpeg).
- Các encoder **BMP, ICO, TIFF, PNM và TGA**, và điểm ảnh giải mã của
  TIFF, BMP, ICO, PNM, DDS và HDR.

## Encoder hoặc decoder khác

| Phần | napi-zig-image | @napi-rs/image | Thay đổi |
| --- | --- | --- | --- |
| Mã hoá JPEG | mozjpeg (`JCP_FASTEST`, bảng Huffman tối ưu, 4:2:0) | encoder baseline của image-rs | Nhỏ hơn khoảng 20% ở cùng chất lượng, và nhanh hơn; không giống từng byte. |
| Giải mã JPEG | IDCT và upsampling của libjpeg (mozjpeg) | zune-jpeg | Điểm ảnh có thể lệch vài mức. |
| `compressJpeg()` với quality dưới 100 | mozjpeg, profile nén tối đa với trellis quantisation | encoder baseline của image-rs | Nhỏ hơn khoảng 36% ở quality 75, chậm hơn. Đầu vào bị cắt cụt có thể báo thông điệp lỗi khác. |
| AVIF | libaom 3.15 + libavif 1.4, tinh chỉnh theo SSIM như upstream | libaom 3.11 (mã hoá), dav1d (giải mã), libavif 1.0 | Giải mã khớp từng bit; file mã hoá khác vài byte. |
| ICO | mục PNG từ encoder PNG của bản port (thiết lập nhanh) | mục PNG | Header và điểm ảnh giải mã giống; phần dữ liệu không giống từng byte. |
| TIFF nén JPEG | mozjpeg | zune-jpeg | Điểm ảnh có thể lệch khoảng một mức. Cùng các biến thể được chấp nhận và cùng lỗi. |
| JPEG XL | libjxl + skcms, port phần tone mapping của upstream | jxl-rs + moxcms | Lossless sRGB, PQ / HLG (không XYB) và orientation khớp hoàn toàn; file wide-gamut và lossy lệch tối đa 1 mức; file HDR mã hoá XYB có thể lệch nhiều hơn. Thông điệp lỗi sau `Decode jxl image failed: ` là của libjxl. |
| HEIC | cùng API hệ điều hành, nạp lúc chạy | ImageIO, WIC | Cross-compile không cần SDK. |
| Giải mã PNG | không kiểm tra CRC của chunk | crate png từ chối chunk quan trọng có CRC sai | File hỏng có thể vẫn giải mã được ở đây. |
| SVG | front end Zig + lunasvg + plutovg | resvg | Xem bên dưới. |

**Các định dạng upstream không giải mã** (GIF, OpenEXR, Farbfeld, QOI, và
TGA, thứ image-rs không bao giờ nhận diện) báo lỗi với thông điệp của
upstream, và `farbfeld()` báo lỗi như của upstream.

**SIMD**: các binary x86-64 portable mang các kernel Zig nóng (`fastResize`,
`resize`, bộ lọc PNG, `pngQuantize`, `blur`) ba lần, cho x86-64 baseline,
x86-64-v3 (AVX2) và x86-64-v4 (AVX-512), và chọn một bản lúc chạy; mọi mức
cho ra cùng byte. `NZI_SIMD=baseline` hoặc `NZI_SIMD=x86-64-v3` giới hạn mức.

**Kích thước**: khoảng 9-13 MB cho mỗi nền tảng native, so với khoảng 22 MB
của upstream. libaom chiếm 5,5-7,8 MB, libjxl (kèm libc++) 1,1-1,6 MB, kết
xuất SVG 0,8-1,1 MB cộng khoảng 1 MB cho chữ (HarfBuzz, SheenBidi, dàn chữ).

## SVG {#svg}

`Transformer.fromSvg()` làm đúng như của upstream: cùng các đầu vào được
chấp nhận (chuỗi, `Uint8Array` / `Buffer`, svgz nén gzip), cùng kích thước
raster (kích thước của SVG, nhân với luỹ thừa của hai nhỏ nhất để rộng hoặc
cao ít nhất 1000 px), cùng cách đọc màu nền, RGBA thẳng, định dạng `"svg"`,
và cùng thông điệp lỗi. Port resvg cùng bộ xử lý chữ của nó sẽ là khoảng 60
nghìn dòng Rust, nên công việc được chia:

- **Bằng Zig**: mọi thứ quyết định SVG *có* được vẽ không và vẽ *ở kích thước
  nào*, cùng các lỗi: port của roxmltree, các kiểm tra gốc của usvg, tính
  kích thước, lọc phần tử, stylesheet `<style>`, xử lý khoảng trắng của chữ,
  và bộ đọc màu của svgtypes cho `background`.
- **Bằng C/C++**: kết xuất bằng [lunasvg](https://github.com/sammycage/lunasvg)
  và [plutovg](https://github.com/sammycage/plutovg), với vài thay đổi nhỏ để
  khớp resvg thường xuyên hơn.
- **Chữ**: port C++ phần dàn chữ của usvg và của fontdb, trên HarfBuzz và
  SheenBidi: cùng cách chọn font, kerning, ligature, chữ phức tạp, bidi,
  `textPath`, chế độ viết dọc và phần còn lại.

### Độ trung thực

Đo so với chính `@napi-rs/image` 1.16.0. Với mỗi điểm ảnh, lấy độ lệch lớn
nhất giữa các kênh đã premultiply; một ảnh *khớp* khi dưới 0,1% điểm ảnh lệch
quá 32, *gần* khi dưới 1%, *xấp xỉ* khi dưới 5%.

| Bộ ảnh | Bộ kết xuất | Khớp | Gần | Xấp xỉ | Khác | Lỗi |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| bộ test của resvg (1817 file) | napi-zig-image | 1643 | 88 | 20 | 47 | 19 |
| | sharp (librsvg) | 999 | 137 | 365 | 297 | 19 |
| không tính `filters/` và `text/` (1001) | napi-zig-image | 885 | 41 | 17 | 46 | 12 |
| | sharp (librsvg) | 799 | 29 | 40 | 121 | 12 |
| chỉ `filters/` (418) | napi-zig-image | 411 | 0 | 0 | 0 | 7 |
| chỉ `text/` (398) | napi-zig-image | 347 | 47 | 3 | 1 | 0 |
| icon và logo thực tế (995) | napi-zig-image | 993 | 2 | 0 | 0 | 0 |
| | sharp (librsvg) | 978 | 16 | 1 | 0 | 0 |

Các lỗi là những file mà chính upstream cũng lỗi hoặc từ chối. Những gì còn
khác:

- Vài chục trường hợp biên ngoài phần chữ: giá trị thuộc tính bất thường
  (`fr` trên gradient tròn, `gradientTransform` không hợp lệ, vài cú pháp
  màu), `paint-order` với marker, `overflow` trên marker, đơn vị `em` trong
  dash array, mask và pattern đệ quy.
- **Chữ**: glyph màu (font emoji) không được vẽ màu;
  `text-rendering: optimizeSpeed` vẫn khử răng cưa; đường viền glyph lấy từ
  HarfBuzz thay vì skrifa, nên điểm ảnh ở mép hơi khác.
- Khử răng cưa hơi khác (plutovg dùng bộ raster của FreeType), nên PNG của
  cùng một SVG không giống từng byte.
- Trong WebAssembly, chữ hoàn toàn không được vẽ: không có font.
