# Benchmark

napi-zig-image so với [`@napi-rs/image`](https://github.com/Brooooooklyn/Image)
1.16.0 và [sharp](https://sharp.pixelplumbing.com) ở bản native, và so với
bản WebAssembly của upstream. Các script nằm trong thư mục `bench/` của
repository; `bench/README.md` có mọi con số và cách đo lại.

::: warning Hãy đọc như những khoảng
Số liệu lấy từ một VM Linux x64 4 vCPU dùng chung (Intel Xeon 2,3 GHz có
AVX-512, Node 22), và có nhiễu: hai lần đo cùng một phép thường lệch nhau
10-20%. Hãy coi chênh lệch dưới khoảng 15% là ngang nhau. Binary của
napi-zig-image là bản portable `linux-x64-gnu`, tự chọn mức SIMD lúc chạy,
như các binary dựng sẵn của @napi-rs/image và sharp.
:::

## Thông lượng pipeline

`bench.mjs`, port từ benchmark của chính upstream: cả một pipeline (giải mã,
xoay theo EXIF, resize, mã hoá) với bốn tác vụ song song, 4 giây cho mỗi thư
viện. Đầu vào là `with-exif.jpg` và, với PNG, một file RGBA 1024×681.

<BenchChart set="throughput" />

Pipeline JPEG là chỗ bản port khác nhiều nhất: nó mã hoá bằng mozjpeg (profile
`JCP_FASTEST`, bảng Huffman tối ưu) trong khi upstream dùng encoder baseline
viết thuần Rust của image-rs, và file nhỏ hơn khoảng 20% ở cùng chất lượng.
AVIF ở cả hai bên đều là libaom, nên ngang nhau.

## Từng phép xử lý

`micro.mjs`: độ trễ trung vị của từng phép, không chạy song song. Resize và
mã hoá bắt đầu từ RGBA thô, để không tính giải mã hai lần. sharp chạy với
`sharp.concurrency(1)` và `sharp.cache(false)`, để thư viện nào cũng dùng một
nhân cho mỗi phép. Đầu vào: `un-optimized.png` (RGBA 1024×681) và
`un-optimized.jpg` (RGB 1024×678); đầu vào AVIF, TIFF và BMP là PNG đó do
@napi-rs/image mã hoá.

<BenchChart set="micro" />

<details>
<summary>Dạng bảng, kèm kích thước đầu ra</summary>

| Phép | napi-zig-image | @napi-rs/image | sharp | Kích thước (zig / rs / sharp) |
| --- | ---: | ---: | ---: | --- |
| giải mã PNG | **4.62 ms** | 5.49 ms | 8.92 ms | |
| giải mã JPEG | **3.77 ms** | 4.40 ms | 12.27 ms | |
| resize Lanczos3 → 256 (`resize`) | **3.94 ms** | 9.03 ms | 7.62 ms | |
| resize Lanczos3 → 256 (`fastResize`) | 2.96 ms | 3.07 ms | 7.07 ms | |
| mã hoá PNG (mặc định) | **29.88 ms** | 36.63 ms | 35.39 ms | 1222088 / 1218839 / 1220643 B |
| mã hoá JPEG q90 | **7.63 ms** | 17.51 ms | 9.07 ms | 182155 / 233156 / 182137 B |
| mã hoá WebP q90 | 70.27 ms | 59.80 ms | 79.69 ms | 150666 B (cả ba) |
| mã hoá WebP lossless | 241.25 ms | 220.23 ms | 282.73 ms | 689076 / 689076 / 689410 B |
| mã hoá AVIF (q80, speed 5, 4:4:4) | 1168.90 ms | 1092.55 ms | 4129.07 ms | 154047 / 153913 / 122565 B |
| giải mã AVIF | 37.81 ms | 37.40 ms | 51.51 ms | |
| mã hoá TIFF | 1.09 ms | 0.97 ms | 5.18 ms (LZW) | 2789614 / 2789614 / 132336 B |
| giải mã TIFF | **1.09 ms** | 1.34 ms | 2.22 ms | |
| mã hoá BMP | **1.17 ms** | 1.65 ms | | 2789498 B (cả hai) |
| giải mã BMP | **1.68 ms** | 2.09 ms | | |
| giải mã JXL (lossy, distance 1) | **10.88 ms** | 19.60 ms | | |
| giải mã JXL (lossless) | **40.50 ms** | 123.90 ms | | |
| `fromSvg(debian).rawPixels()` | **6.60 ms** | 17.20 ms | 15.15 ms | |
| `fromSvg(debian).png()` | 29.80 ms | 33.92 ms | 25.88 ms | 78143 / 54937 / 83233 B |

libvips dựng sẵn của sharp không hỗ trợ BMP và JPEG XL. Các dòng JXL và
`fromSvg(debian).rawPixels()` được đo lại sau đợt tối ưu (cột zig và rs
trong cùng một lần chạy). Các dòng giải mã PNG, JPEG, TIFF, BMP và mã hoá
TIFF, BMP được đo lại sau khi bộ cấp phát giữ lại vài khối cỡ ảnh đã giải
phóng cho các lần gọi sau (ít page fault hơn; trung vị của ba lần chạy, cột
zig và rs trong cùng các lần chạy).

</details>

- **WebP** ở cả hai bên đều là libwebp với cùng thiết lập: file giống từng
  byte, thời gian chỉ khác do nhiễu và cờ build.
- **resize** giống từng byte với upstream và nhanh hơn nhờ pass dọc được
  vector hoá; **fastResize** tái tạo chính xác phép tích chập dấu phẩy tĩnh
  của fast_image_resize.
- **Mã hoá PNG** dùng libdeflate mức 6 (upstream: miniz_oxide mức 6), với một
  tinh chỉnh bộ so khớp giúp giảm một nửa chi phí cho các vùng phẳng dài.
- **JPEG XL** ở đây là libjxl 0.13, upstream là jxl-rs, giải mã file lossy
  nhanh hơn 15-40%.
- Kết xuất **SVG** (lunasvg + plutovg) nhanh hơn resvg một chút; PNG lớn hơn
  vì mép khử răng cưa của plutovg có nhiều giá trị khác nhau hơn.

## Hàm tối ưu {#optimizers}

`losslessCompressPng` và `pngQuantize` dùng nhiều luồng mỗi lần gọi ở cả
napi-zig-image lẫn @napi-rs/image. Các hàng của sharp là phép tương đương một
luồng gần nhất: mã hoá lại zlib mức 9, libimagequant (`palette: true`) và mã
hoá lại mozjpeg có mất mát; sharp không có chuyển mã JPEG lossless.

<BenchChart set="optimizers" />

| Phép | Kích thước (zig / rs / sharp) |
| --- | --- |
| `losslessCompressPng` | 893539 / 893539 / 1024318 B |
| `pngQuantize` (mặc định) | 288650 / 288650 / 314832 B |
| `pngQuantize` `maxQuality: 75` | 262547 / 262547 / 315675 B |
| `compressJpeg` (lossless) | 186301 / 186301 B |
| `compressJpeg` `quality: 75` | 65613 / 102088 / 65603 B |

`compressJpeg` có quality ở đây chậm hơn là có chủ đích: profile nén tối đa
của mozjpeg với trellis quantisation, cho file nhỏ hơn của upstream khoảng
36% ở quality 75.

## WebAssembly {#webassembly}

`bench/wasm.mjs`, trong Node.js: bản `wasm32-wasi-threads` của package này so
với `@napi-rs/image-wasm32-wasi` của upstream, kèm bản native để tham chiếu.
Mỗi hàng là độ trễ trung vị của một lần gọi async tại một thời điểm.

<BenchChart set="wasm" />

| | napi-zig-image (wasm) | @napi-rs/image-wasm32-wasi | napi-zig-image (native) |
| --- | ---: | ---: | ---: |
| thông lượng: JPEG → resize(256) → WebP q75, 4 song song | **157.4 ops/s** | 108.0 ops/s | 394.3 ops/s |

- Bản này bật SIMD128 (libwebp, Highway / libjxl, các kernel `@Vector` của Zig
  như `resize`); bản của upstream thì không. libaom, mozjpeg và libdeflate
  không có SIMD cho wasm và chạy code C.
- Giải mã JPEG ở đây là IDCT C của mozjpeg (SIMD của nó chỉ có cho x86 và
  Arm), upstream dùng zune-jpeg, nhanh hơn trên wasm. Giải mã PNG cũng chậm
  hơn.
- `losslessCompressPng` và `pngQuantize` dùng một luồng mỗi lần gọi trên
  wasm; bản native dùng mọi nhân.

## Kích thước binary

<BenchChart set="size" />

Addon native nặng 9-13 MB tuỳ nền tảng (upstream: khoảng 22 MB). libaom, bộ
mã hoá và giải mã AV1 kèm SIMD, chiếm 5,5-7,8 MB trong đó. Binary x86-64
portable mang các kernel Zig nóng ba lần (baseline, AVX2, AVX-512), tốn
khoảng 570 KB.
