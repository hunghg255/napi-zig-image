// AVIF encode / decode through libavif (with libaom), as upstream's
// `libavif` crate (0.14) drives it: same encoder settings, same RGB <-> YUV
// conversion parameters. Declared in src/avif.zig.
#include <stdint.h>
#include <string.h>

#include "avif/avif.h"

// Returns an avifResult (0 = AVIF_RESULT_OK). `channels` is 3 (RGB) or 4
// (RGBA). On success *out is malloc'd (libavif allocates with malloc).
int nzi_avif_encode(const uint8_t *pixels, uint32_t width, uint32_t height, int channels, int quality,
                    int alpha_quality, int speed, int threads, int yuv_format, uint8_t **out, size_t *out_len) {
  avifEncoder *encoder = avifEncoderCreate();
  if (!encoder) return AVIF_RESULT_OUT_OF_MEMORY;
  // libavif-rs: quality and alpha quality clamped to 100, speed to 10,
  // threads at least 1.
  encoder->quality = quality > 100 ? 100 : quality;
  encoder->qualityAlpha = alpha_quality > 100 ? 100 : alpha_quality;
  encoder->speed = speed > 10 ? 10 : speed;
  encoder->maxThreads = threads < 1 ? 1 : threads;
  // libavif 1.4 tunes the color planes for libaom's "iq" metric when
  // libaom is 3.13 or newer; upstream's libavif 1.0 (with libaom 3.11)
  // tunes them for SSIM. "iq" costs about 30% more time per image (for
  // files about 10% smaller), so keep upstream's metric. (Alpha keeps
  // libavif's PSNR.)
  if (avifEncoderSetCodecSpecificOption(encoder, "c:tune", "ssim") != AVIF_RESULT_OK) {
    avifEncoderDestroy(encoder);
    return AVIF_RESULT_OUT_OF_MEMORY;
  }

  avifImage *image;
  size_t len = (size_t)width * height * channels;
  if ((uint64_t)width * height == len) {
    // `AvifImage::from_luma8` (only reached by an empty image).
    image = avifImageCreate(width, height, 8, AVIF_PIXEL_FORMAT_YUV400);
    if (image) avifImageAllocatePlanes(image, AVIF_PLANES_YUV);
  } else {
    // `RgbPixels::new(..).to_image(format)`.
    avifRGBImage rgb;
    memset(&rgb, 0, sizeof(rgb));
    rgb.width = width;
    rgb.height = height;
    rgb.depth = 8;
    rgb.format = channels == 4 ? AVIF_RGB_FORMAT_RGBA : AVIF_RGB_FORMAT_RGB;
    rgb.chromaUpsampling = AVIF_CHROMA_UPSAMPLING_BILINEAR;
    rgb.chromaDownsampling = AVIF_CHROMA_DOWNSAMPLING_BEST_QUALITY;
    rgb.avoidLibYUV = AVIF_FALSE;
    rgb.ignoreAlpha = AVIF_FALSE;
    rgb.alphaPremultiplied = AVIF_FALSE;
    rgb.isFloat = AVIF_FALSE;
    rgb.maxThreads = 1;
    rgb.pixels = (uint8_t *)pixels;
    rgb.rowBytes = (uint32_t)channels * width;
    image = avifImageCreate(width, height, 8, (avifPixelFormat)yuv_format);
    if (image) {
      avifImageAllocatePlanes(image, AVIF_PLANES_YUV);
      // (The result is ignored upstream too.)
      avifImageRGBToYUV(image, &rgb);
    }
  }
  if (!image) {
    avifEncoderDestroy(encoder);
    return AVIF_RESULT_OUT_OF_MEMORY;
  }

  avifRWData data = AVIF_DATA_EMPTY;
  avifResult result = avifEncoderWrite(encoder, image, &data);
  avifImageDestroy(image);
  avifEncoderDestroy(encoder);
  if (result != AVIF_RESULT_OK) {
    avifRWDataFree(&data);
    return result;
  }
  *out = data.data;
  *out_len = data.size;
  return AVIF_RESULT_OK;
}

// `libavif::decode_rgb`: decodes with the default decoder settings and
// converts to 8-bit RGBA (alpha 255 without an alpha plane). On success
// *out is malloc'd, width * height * 4 bytes.
int nzi_avif_decode(const uint8_t *data, size_t len, uint8_t **out, uint32_t *width, uint32_t *height) {
  avifImage *image = avifImageCreateEmpty();
  if (!image) return AVIF_RESULT_OUT_OF_MEMORY;
  avifDecoder *decoder = avifDecoderCreate();
  if (!decoder) {
    avifImageDestroy(image);
    return AVIF_RESULT_OUT_OF_MEMORY;
  }
  avifResult result = avifDecoderReadMemory(decoder, image, data, len);
  avifDecoderDestroy(decoder);
  if (result != AVIF_RESULT_OK) {
    avifImageDestroy(image);
    return result;
  }
  avifRGBImage rgb;
  memset(&rgb, 0, sizeof(rgb));
  avifRGBImageSetDefaults(&rgb, image);
  rgb.format = AVIF_RGB_FORMAT_RGBA;
  rgb.depth = 8;
  result = avifRGBImageAllocatePixels(&rgb);
  if (result != AVIF_RESULT_OK) {
    avifImageDestroy(image);
    return result;
  }
  // (Upstream ignores the conversion's result.)
  avifImageYUVToRGB(image, &rgb);
  avifImageDestroy(image);
  *out = rgb.pixels;
  *width = rgb.width;
  *height = rgb.height;
  return AVIF_RESULT_OK;
}
