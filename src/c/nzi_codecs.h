// C ABI of the codec glue, mirrored by `extern` declarations in src/codecs.zig.
#ifndef NZI_CODECS_H
#define NZI_CODECS_H
#include <stddef.h>

struct nzi_jpeg_info {
  unsigned width, height;
  int components, gray;
};
struct nzi_jpeg_image {
  unsigned char *pixels;
  unsigned width, height;
  int channels;
};

int nzi_jpeg_info(const unsigned char *data, size_t len, struct nzi_jpeg_info *info, char *msg, size_t msg_len);
int nzi_jpeg_decode(const unsigned char *data, size_t len, struct nzi_jpeg_image *out, char *msg, size_t msg_len);
int nzi_jpeg_decode_raw(const unsigned char *data, size_t len, struct nzi_jpeg_image *out, char *msg, size_t msg_len);
int nzi_jpeg_encode(const unsigned char *pixels, unsigned width, unsigned height, int channels, int quality,
                    int progressive, unsigned char **out, size_t *out_len, char *msg, size_t msg_len);
int nzi_jpeg_transcode(const unsigned char *data, size_t len, int optimize_scans, unsigned char **out,
                       size_t *out_len, char *msg, size_t msg_len);
int nzi_jpeg_encode_max(const unsigned char *pixels, unsigned width, unsigned height, int channels, int quality,
                        unsigned char **out, size_t *out_len, char *msg, size_t msg_len);

struct nzi_webp_info {
  int width, height, has_alpha, has_animation, format;
};
int nzi_webp_info(const unsigned char *data, size_t len, struct nzi_webp_info *info);
unsigned char *nzi_webp_decode(const unsigned char *data, size_t len, int rgba, int *width, int *height);
size_t nzi_webp_encode(const unsigned char *pixels, int width, int height, int channels, float quality,
                       int lossless, unsigned char **out);
void nzi_free(void *p);
#endif
