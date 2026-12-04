// The messages between the demo page and its worker. The enum values are
// those of napi-zig-image's index.d.ts.

export type Op =
  | { type: 'rotate'; orientation: number }
  // (height: null or '' keeps the aspect ratio)
  | { type: 'resize'; width: number; height: number | null; filter: number; fit: number }
  | { type: 'fastResize'; width: number; height: number | null; filter: number; fit: number }
  | { type: 'crop'; x: number; y: number; width: number; height: number }
  | { type: 'blur'; sigma: number }
  | { type: 'unsharpen'; sigma: number; threshold: number }
  | { type: 'grayscale' }
  | { type: 'invert' }
  | { type: 'adjustContrast'; value: number }
  | { type: 'brighten'; value: number }
  | { type: 'huerotate'; value: number }
  | { type: 'opacity'; value: number }

export type OpType = Op['type']

export type OutputFormat =
  | 'webp'
  | 'webpLossless'
  | 'avif'
  | 'jpeg'
  | 'png'
  | 'losslessCompressPng'
  | 'pngQuantize'
  | 'compressJpeg'
  | 'bmp'
  | 'tiff'
  | 'ico'
  | 'pnm'
  | 'tga'

export interface OutputSpec {
  format: OutputFormat
  quality: number
  speed: number
  chromaSubsampling: number
  compressionType: number
  filterType: number
  strip: boolean
  minQuality: number
  maxQuality: number
  colors: number
}

export interface Job {
  id: number
  input: ArrayBuffer
  isSvg: boolean
  svgBackground: string
  ops: Op[]
  output: OutputSpec
}

export interface ImageInfo {
  width: number
  height: number
  format: string
  orientation: number | null
  /** A PNG of the image, when the browser cannot display its format. */
  preview?: ArrayBuffer
  /** The library does not decode the format; the browser did (fromRgbaPixels). */
  decodedBy?: 'browser'
}

export type WorkerRequest =
  | { type: 'init'; entry: string }
  | { type: 'inspect'; id: number; input: ArrayBuffer; isSvg: boolean; svgBackground: string }
  | { type: 'run'; job: Job }
  | { type: 'cancel'; id: number }

export type WorkerResponse =
  | { type: 'ready'; target: string; ms: number; isolated: boolean }
  | { type: 'fatal'; error: string }
  | { type: 'inspected'; id: number; info: ImageInfo }
  | { type: 'result'; id: number; output: ArrayBuffer; ms: number; info: ImageInfo }
  | { type: 'error'; id: number; error: string }
