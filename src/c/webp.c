// WebP glue over libwebp's simple API (what upstream's `webp` crate calls).
#include <stdlib.h>

#include "nzi_codecs.h"
#include "src/webp/decode.h"
#include "src/webp/encode.h"

int nzi_webp_info(const unsigned char *data, size_t len, struct nzi_webp_info *info) {
  WebPBitstreamFeatures f;
  if (WebPGetFeatures(data, len, &f) != VP8_STATUS_OK) return -1;
  info->width = f.width;
  info->height = f.height;
  info->has_alpha = f.has_alpha;
  info->has_animation = f.has_animation;
  info->format = f.format;
  return 0;
}

unsigned char *nzi_webp_decode(const unsigned char *data, size_t len, int rgba, int *width, int *height) {
  return rgba ? WebPDecodeRGBA(data, len, width, height) : WebPDecodeRGB(data, len, width, height);
}

size_t nzi_webp_encode(const unsigned char *pixels, int width, int height, int channels, float quality,
                       int lossless, unsigned char **out) {
  int stride = width * channels;
  *out = NULL;
  if (lossless)
    return channels == 4 ? WebPEncodeLosslessRGBA(pixels, width, height, stride, out)
                         : WebPEncodeLosslessRGB(pixels, width, height, stride, out);
  return channels == 4 ? WebPEncodeRGBA(pixels, width, height, stride, quality, out)
                       : WebPEncodeRGB(pixels, width, height, stride, quality, out);
}

// libwebp and libjpeg's memory destination both allocate with malloc.
void nzi_free(void *p) { free(p); }
