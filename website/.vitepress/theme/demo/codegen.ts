// The JavaScript that does what the demo does with the current settings.
import type { Op, OutputSpec } from './types'

export const RESIZE_FILTERS = ['Nearest', 'Triangle', 'CatmullRom', 'Gaussian', 'Lanczos3']
export const FAST_FILTERS = ['Box', 'Bilinear', 'Hamming', 'CatmullRom', 'Mitchell', 'Lanczos3']
export const FITS = ['Cover', 'Fill', 'Inside']
export const ORIENTATIONS = [
  'EXIF',
  'Horizontal',
  'MirrorHorizontal',
  'Rotate180',
  'MirrorVertical',
  'MirrorHorizontalAndRotate270Cw',
  'Rotate90Cw',
  'MirrorHorizontalAndRotate90Cw',
  'Rotate270Cw',
]
export const CHROMA = ['Yuv444', 'Yuv422', 'Yuv420', 'Yuv400']
export const COMPRESSION = ['Default', 'Fast', 'Best']
export const PNG_FILTERS = ['NoFilter', 'Sub', 'Up', 'Avg', 'Paeth', 'Adaptive']

export function generate(ops: Op[], out: OutputSpec, isSvg: boolean, svgBackground: string, decodedByBrowser: boolean, inputFormat: string) {
  const enums = new Set<string>()
  const lines: string[] = []
  const imports = new Set<string>(['Transformer'])

  const resizeArgs = (op: Extract<Op, { type: 'resize' | 'fastResize' }>, filters: string[], enumName: string) => {
    enums.add(enumName)
    const parts = [`width: ${op.width}`]
    if (op.height) parts.push(`height: ${op.height}`)
    parts.push(`filter: ${enumName}.${filters[op.filter]}`)
    if (op.height) {
      enums.add('ResizeFit')
      parts.push(`fit: ResizeFit.${FITS[op.fit]}`)
    }
    return `{ ${parts.join(', ')} }`
  }

  for (const op of ops) {
    switch (op.type) {
      case 'rotate':
        if (op.orientation) {
          enums.add('Orientation')
          lines.push(`.rotate(Orientation.${ORIENTATIONS[op.orientation]})`)
        } else lines.push('.rotate()')
        break
      case 'resize':
        lines.push(`.resize(${resizeArgs(op, RESIZE_FILTERS, 'ResizeFilterType')})`)
        break
      case 'fastResize':
        lines.push(`.fastResize(${resizeArgs(op, FAST_FILTERS, 'FastResizeFilter')})`)
        break
      case 'crop':
        lines.push(`.crop(${op.x}, ${op.y}, ${op.width}, ${op.height})`)
        break
      case 'blur':
        lines.push(`.blur(${op.sigma})`)
        break
      case 'unsharpen':
        lines.push(`.unsharpen(${op.sigma}, ${op.threshold})`)
        break
      case 'grayscale':
      case 'invert':
        lines.push(`.${op.type}()`)
        break
      default:
        lines.push(`.${op.type}(${op.value})`)
    }
  }

  const source = isSvg
    ? `Transformer.fromSvg(svg${svgBackground ? `, '${svgBackground}'` : ''})`
    : decodedByBrowser
      ? 'Transformer.fromRgbaPixels(rgba, width, height)'
      : 'new Transformer(input)'
  const chain = (encode: string) => [source, ...lines, encode].join('\n  ')

  let body: string
  switch (out.format) {
    case 'png': {
      const opts: string[] = []
      if (out.compressionType) {
        enums.add('CompressionType')
        opts.push(`compressionType: CompressionType.${COMPRESSION[out.compressionType]}`)
      }
      if (out.filterType) {
        enums.add('FilterType')
        opts.push(`filterType: FilterType.${PNG_FILTERS[out.filterType]}`)
      }
      body = `const output = await ${chain(`.png(${opts.length ? `{ ${opts.join(', ')} }` : ''})`)}`
      break
    }
    case 'jpeg':
    case 'webp':
      body = `const output = await ${chain(`.${out.format}(${out.quality})`)}`
      break
    case 'webpLossless':
    case 'bmp':
    case 'tiff':
    case 'ico':
    case 'pnm':
    case 'tga':
      body = `const output = await ${chain(`.${out.format}()`)}`
      break
    case 'avif': {
      enums.add('ChromaSubsampling')
      body = `const output = await ${chain(`.avif({ quality: ${out.quality}, speed: ${out.speed}, chromaSubsampling: ChromaSubsampling.${CHROMA[out.chromaSubsampling]} })`)}`
      break
    }
    case 'losslessCompressPng':
    case 'pngQuantize': {
      imports.add(out.format)
      const direct = ops.length === 0 && !isSvg && !decodedByBrowser && inputFormat === 'png'
      const opts =
        out.format === 'losslessCompressPng'
          ? out.strip
            ? '{ strip: true }'
            : ''
          : `{ minQuality: ${out.minQuality}, maxQuality: ${out.maxQuality}, speed: ${out.speed}${out.colors ? `, colors: ${out.colors}` : ''} }`
      body = direct
        ? `const output = await ${out.format}(input${opts ? `, ${opts}` : ''})`
        : `const png = await ${chain('.png()')}\nconst output = await ${out.format}(png${opts ? `, ${opts}` : ''})`
      break
    }
    case 'compressJpeg': {
      imports.add('compressJpeg')
      const direct = ops.length === 0 && !isSvg && !decodedByBrowser && inputFormat === 'jpeg'
      const opts = out.quality < 100 ? `, { quality: ${out.quality} }` : ''
      body = direct
        ? `const output = await compressJpeg(input${opts})`
        : `const jpeg = await ${chain('.jpeg(100)')}\nconst output = await compressJpeg(jpeg${opts})`
      break
    }
  }
  const names = [...imports, ...[...enums].sort()]
  return `import { ${names.join(', ')} } from '@hunghg255/napi-zig-image'\n\n${body}`
}
