// Numbers and tables shared by the landing page, the benchmark page and the
// formats page (English and Vietnamese). The benchmark numbers are those of
// bench/README.md: a shared 4-vCPU Linux x64 VM, Node 22; treat differences
// under about 15% as ties.

export type SeriesKey = 'zig' | 'rs' | 'sharp' | 'zigWasm' | 'rsWasm' | 'zigNative'

export const SERIES: Record<SeriesKey, { name: string; color: string }> = {
  zig: { name: 'napi-zig-image', color: 'var(--nzi-s-zig)' },
  rs: { name: '@napi-rs/image', color: 'var(--nzi-s-rs)' },
  sharp: { name: 'sharp', color: 'var(--nzi-s-sharp)' },
  zigWasm: { name: 'napi-zig-image (wasm)', color: 'var(--nzi-s-zig)' },
  rsWasm: { name: '@napi-rs/image-wasm32-wasi', color: 'var(--nzi-s-rs)' },
  zigNative: { name: 'napi-zig-image (native)', color: 'var(--nzi-s-sharp)' },
}

export interface BenchRow {
  label: string
  vi?: string
  /** One value per series; null where the library has no such operation. */
  values: (number | null)[]
}

export interface BenchSet {
  unit: string
  higherIsBetter: boolean
  series: SeriesKey[]
  rows: BenchRow[]
}

export const BENCH: Record<string, BenchSet> = {
  throughput: {
    unit: 'ops/s',
    higherIsBetter: true,
    series: ['zig', 'rs', 'sharp'],
    rows: [
      { label: 'JPEG → rotate → resize(225) → JPEG q75', vi: 'JPEG → xoay → resize(225) → JPEG q75', values: [901, 417, 178] },
      { label: 'PNG → fastResize(256) → PNG', values: [448, 308, 126] },
      { label: 'JPEG → rotate → resize(225) → WebP q75', vi: 'JPEG → xoay → resize(225) → WebP q75', values: [313, 231, 141] },
      { label: 'JPEG → rotate → resize(225) → AVIF q70', vi: 'JPEG → xoay → resize(225) → AVIF q70', values: [15, 16, 7] },
    ],
  },
  micro: {
    unit: 'ms',
    higherIsBetter: false,
    series: ['zig', 'rs', 'sharp'],
    rows: [
      { label: 'decode PNG', vi: 'giải mã PNG', values: [6.49, 7.18, 9.85] },
      { label: 'decode JPEG', vi: 'giải mã JPEG', values: [4.9, 5.34, 12.01] },
      { label: 'resize Lanczos3 → 256', values: [3.94, 9.03, 7.62] },
      { label: 'fastResize Lanczos3 → 256', values: [2.96, 3.07, 7.07] },
      { label: 'encode PNG', vi: 'mã hoá PNG', values: [29.88, 36.63, 35.39] },
      { label: 'encode JPEG q90', vi: 'mã hoá JPEG q90', values: [7.63, 17.51, 9.07] },
      { label: 'encode WebP q90', vi: 'mã hoá WebP q90', values: [70.27, 59.8, 79.69] },
      { label: 'encode WebP lossless', vi: 'mã hoá WebP lossless', values: [241.25, 220.23, 282.73] },
      { label: 'encode AVIF (q80, speed 5)', vi: 'mã hoá AVIF (q80, speed 5)', values: [1168.9, 1092.55, 4129.07] },
      { label: 'decode AVIF', vi: 'giải mã AVIF', values: [37.81, 37.4, 51.51] },
      { label: 'decode TIFF', vi: 'giải mã TIFF', values: [1.41, 1.75, 2.47] },
      { label: 'decode BMP', vi: 'giải mã BMP', values: [1.86, 3.37, null] },
      { label: 'decode JXL (lossy)', vi: 'giải mã JXL (lossy)', values: [23.71, 20.23, null] },
      { label: 'fromSvg(debian).png()', values: [29.8, 33.92, 25.88] },
    ],
  },
  optimizers: {
    unit: 'ms',
    higherIsBetter: false,
    series: ['zig', 'rs', 'sharp'],
    rows: [
      { label: 'losslessCompressPng', values: [284.3, 391.02, 297.36] },
      { label: 'pngQuantize', values: [654.93, 917.03, 618.05] },
      { label: 'pngQuantize maxQuality 75', values: [621.85, 951.09, 680.26] },
      { label: 'compressJpeg (lossless)', values: [59.03, 79.91, null] },
      { label: 'compressJpeg quality 75', values: [43.42, 24.2, 72.2] },
    ],
  },
  size: {
    unit: 'MB',
    higherIsBetter: false,
    series: ['zig', 'rs'],
    rows: [
      { label: 'native addon, linux-x64-gnu', vi: 'addon native, linux-x64-gnu', values: [13.2, 22] },
      { label: 'WebAssembly module', vi: 'module WebAssembly', values: [8.6, 12.2] },
      { label: 'WebAssembly module, gzipped', vi: 'module WebAssembly, gzip', values: [2.5, 4.2] },
    ],
  },
  wasm: {
    unit: 'ms',
    higherIsBetter: false,
    series: ['zigWasm', 'rsWasm', 'zigNative'],
    rows: [
      { label: 'decode PNG', vi: 'giải mã PNG', values: [14.14, 10.16, 6.74] },
      { label: 'decode JPEG', vi: 'giải mã JPEG', values: [14.16, 8.54, 5.27] },
      { label: 'decode WebP', vi: 'giải mã WebP', values: [24.35, 63.42, 11.33] },
      { label: 'decode AVIF', vi: 'giải mã AVIF', values: [89.63, 122.25, 28.84] },
      { label: 'resize Lanczos3 → 256', values: [21.78, 27.12, 4.67] },
      { label: 'encode PNG', vi: 'mã hoá PNG', values: [43.05, 68.65, 46.61] },
      { label: 'encode JPEG q90', vi: 'mã hoá JPEG q90', values: [20.31, 47.62, 7.72] },
      { label: 'encode WebP q90', vi: 'mã hoá WebP q90', values: [202.95, 213.53, 66.89] },
      { label: 'encode AVIF q70 speed 8', vi: 'mã hoá AVIF q70 speed 8', values: [707.1, 755.96, 210.31] },
      { label: 'fromSvg → PNG', values: [82.07, 65.85, 49.29] },
      { label: 'losslessCompressPng', values: [747.9, 777.06, 281.5] },
    ],
  },
}

/**
 * The formats, in the order of the colour checker card's patches. `read` /
 * `write`: decoded / encoded by napi-zig-image (natively and in wasm unless
 * `note` says otherwise).
 */
export interface Format {
  name: string
  read: boolean
  write: boolean
  methods: string
  engine: string
  note?: string
  noteVi?: string
}

export const FORMATS: Format[] = [
  { name: 'PNG', read: true, write: true, methods: 'png(), losslessCompressPng(), pngQuantize()', engine: 'Zig codec + libdeflate; oxipng port' },
  { name: 'JPEG', read: true, write: true, methods: 'jpeg(), compressJpeg()', engine: 'mozjpeg' },
  { name: 'WebP', read: true, write: true, methods: 'webp(), webpLossless()', engine: 'libwebp' },
  { name: 'AVIF', read: true, write: true, methods: 'avif()', engine: 'libavif + libaom' },
  { name: 'JPEG XL', read: true, write: false, methods: '', engine: 'libjxl + skcms', note: 'first frame, converted to sRGB; PQ / HLG tone mapped', noteVi: 'khung đầu tiên, chuyển sang sRGB; tone map PQ / HLG' },
  { name: 'HEIC', read: true, write: true, methods: 'heic()', engine: 'ImageIO (macOS), WIC (Windows)', note: 'macOS and Windows only; not in WebAssembly', noteVi: 'chỉ macOS và Windows; không có trong WebAssembly' },
  { name: 'TIFF', read: true, write: true, methods: 'tiff()', engine: 'Zig port of the tiff crate', note: 'strips, tiles, planar; LZW, PackBits, Deflate, JPEG, CCITT G4', noteVi: 'strip, tile, planar; LZW, PackBits, Deflate, JPEG, CCITT G4' },
  { name: 'SVG', read: true, write: false, methods: 'Transformer.fromSvg()', engine: 'Zig front end + lunasvg + plutovg', note: 'svgz too; no text in WebAssembly (no fonts)', noteVi: 'cả svgz; WebAssembly không vẽ chữ (không có font)' },
  { name: 'BMP', read: true, write: true, methods: 'bmp()', engine: 'Zig port of image-rs' },
  { name: 'ICO', read: true, write: true, methods: 'ico()', engine: 'Zig port of image-rs', note: 'PNG and BMP entries', noteVi: 'mục PNG và BMP' },
  { name: 'PNM', read: true, write: true, methods: 'pnm()', engine: 'Zig port of image-rs', note: 'P1-P7; writes PAM', noteVi: 'P1-P7; ghi PAM' },
  { name: 'TGA', read: false, write: true, methods: 'tga()', engine: 'Zig', note: 'image-rs never detects TGA input, so neither does upstream', noteVi: 'image-rs không nhận diện TGA đầu vào, upstream cũng vậy' },
  { name: 'DDS', read: true, write: false, methods: '', engine: 'Zig port of image-rs', note: 'DXT1, DXT3, DXT5' },
  { name: 'HDR', read: true, write: false, methods: '', engine: 'Zig port of image-rs', note: 'Radiance RGBE', noteVi: 'Radiance RGBE' },
  { name: 'Raw RGBA', read: true, write: true, methods: 'fromRgbaPixels(), rawPixels()', engine: '—' },
]

/** Formats that fail on purpose, with upstream's message. */
export const UNSUPPORTED = ['GIF', 'OpenEXR', 'Farbfeld', 'QOI']
