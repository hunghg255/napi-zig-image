// JPEG glue over mozjpeg's libjpeg API. libjpeg reports errors through
// longjmp, which Zig cannot express, so the setjmp frames live here and the
// Zig side only sees plain return codes.

#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "jpeglib.h"
#include "nzi_codecs.h"

struct nzi_err {
  struct jpeg_error_mgr pub;
  jmp_buf jump;
  char *msg;
  size_t msg_len;
};

static void nzi_error_exit(j_common_ptr cinfo) {
  struct nzi_err *err = (struct nzi_err *)cinfo->err;
  if (err->msg && err->msg_len) {
    char buf[JMSG_LENGTH_MAX];
    (*cinfo->err->format_message)(cinfo, buf);
    strncpy(err->msg, buf, err->msg_len - 1);
    err->msg[err->msg_len - 1] = 0;
  }
  longjmp(err->jump, 1);
}

// Warnings (corrupt data that libjpeg can recover from) are ignored, as
// most decoders do.
static void nzi_output_message(j_common_ptr cinfo) { (void)cinfo; }

static void init_err(struct nzi_err *err, char *msg, size_t msg_len) {
  jpeg_std_error(&err->pub);
  err->pub.error_exit = nzi_error_exit;
  err->pub.output_message = nzi_output_message;
  err->msg = msg;
  err->msg_len = msg_len;
  if (msg && msg_len) msg[0] = 0;
}

int nzi_jpeg_info(const unsigned char *data, size_t len, struct nzi_jpeg_info *info, char *msg, size_t msg_len) {
  struct jpeg_decompress_struct cinfo;
  struct nzi_err err;
  cinfo.err = &err.pub;
  init_err(&err, msg, msg_len);
  if (setjmp(err.jump)) {
    jpeg_destroy_decompress(&cinfo);
    return -1;
  }
  jpeg_create_decompress(&cinfo);
  jpeg_mem_src(&cinfo, data, (unsigned long)len);
  jpeg_read_header(&cinfo, TRUE);
  info->width = cinfo.image_width;
  info->height = cinfo.image_height;
  info->components = cinfo.num_components;
  info->gray = cinfo.jpeg_color_space == JCS_GRAYSCALE;
  jpeg_destroy_decompress(&cinfo);
  return 0;
}

// Decodes to 8-bit gray (1 channel) or RGB (3 channels). CMYK / YCCK
// images are converted to RGB (Adobe files store inverted CMYK). With
// `raw`, the samples stay in the file's color space (no conversion, one
// channel per component), as TIFF's JPEG compression wants them.
static int jpeg_decode(const unsigned char *data, size_t len, int raw, struct nzi_jpeg_image *out, char *msg,
                       size_t msg_len) {
  struct jpeg_decompress_struct cinfo;
  struct nzi_err err;
  unsigned char *volatile pixels = NULL;
  unsigned char *volatile row = NULL;
  cinfo.err = &err.pub;
  init_err(&err, msg, msg_len);
  if (setjmp(err.jump)) {
    jpeg_destroy_decompress(&cinfo);
    free(pixels);
    free(row);
    return -1;
  }
  jpeg_create_decompress(&cinfo);
  jpeg_mem_src(&cinfo, data, (unsigned long)len);
  jpeg_read_header(&cinfo, TRUE);
  int cmyk = !raw && (cinfo.jpeg_color_space == JCS_CMYK || cinfo.jpeg_color_space == JCS_YCCK);
  int channels;
  if (raw) {
    cinfo.out_color_space = cinfo.jpeg_color_space;
    channels = cinfo.num_components;
  } else if (cinfo.jpeg_color_space == JCS_GRAYSCALE) {
    cinfo.out_color_space = JCS_GRAYSCALE;
    channels = 1;
  } else if (cmyk) {
    cinfo.out_color_space = JCS_CMYK;
    channels = 3;
  } else {
    cinfo.out_color_space = JCS_RGB;
    channels = 3;
  }
  // Accurate integer IDCT and fancy upsampling (libjpeg's defaults).
  jpeg_start_decompress(&cinfo);
  size_t w = cinfo.output_width, h = cinfo.output_height;
  size_t stride = w * channels;
  if (w == 0 || h == 0 || stride / channels != w || (h && stride * h / h != stride)) {
    jpeg_destroy_decompress(&cinfo);
    return -2;
  }
  pixels = malloc(stride * h);
  if (!pixels) {
    jpeg_destroy_decompress(&cinfo);
    return -3;
  }
  if (cmyk) {
    row = malloc(w * 4);
    if (!row) {
      jpeg_destroy_decompress(&cinfo);
      free(pixels);
      return -3;
    }
  }
  int adobe_inverted = cinfo.saw_Adobe_marker;
  while (cinfo.output_scanline < cinfo.output_height) {
    unsigned char *dst = pixels + stride * cinfo.output_scanline;
    if (!cmyk) {
      JSAMPROW rows[1] = {dst};
      jpeg_read_scanlines(&cinfo, rows, 1);
    } else {
      JSAMPROW rows[1] = {row};
      jpeg_read_scanlines(&cinfo, rows, 1);
      for (size_t x = 0; x < w; x++) {
        unsigned c = row[4 * x], m = row[4 * x + 1], y = row[4 * x + 2], k = row[4 * x + 3];
        if (!adobe_inverted) {
          c = 255 - c;
          m = 255 - m;
          y = 255 - y;
          k = 255 - k;
        }
        dst[3 * x] = (unsigned char)((c * k + 127) / 255);
        dst[3 * x + 1] = (unsigned char)((m * k + 127) / 255);
        dst[3 * x + 2] = (unsigned char)((y * k + 127) / 255);
      }
    }
  }
  jpeg_finish_decompress(&cinfo);
  jpeg_destroy_decompress(&cinfo);
  free(row);
  out->pixels = pixels;
  out->width = (unsigned)w;
  out->height = (unsigned)h;
  out->channels = channels;
  return 0;
}

int nzi_jpeg_decode(const unsigned char *data, size_t len, struct nzi_jpeg_image *out, char *msg, size_t msg_len) {
  return jpeg_decode(data, len, 0, out, msg, msg_len);
}

int nzi_jpeg_decode_raw(const unsigned char *data, size_t len, struct nzi_jpeg_image *out, char *msg, size_t msg_len) {
  return jpeg_decode(data, len, 1, out, msg, msg_len);
}

// Encodes 8-bit gray (channels = 1) or RGB (channels = 3) pixels. The
// output is malloc'd; free it with free().
int nzi_jpeg_encode(const unsigned char *pixels, unsigned width, unsigned height, int channels, int quality,
                    int progressive, unsigned char **out, size_t *out_len, char *msg, size_t msg_len) {
  struct jpeg_compress_struct cinfo;
  struct nzi_err err;
  unsigned char *volatile buf = NULL;
  unsigned long buf_len = 0;
  cinfo.err = &err.pub;
  init_err(&err, msg, msg_len);
  if (setjmp(err.jump)) {
    jpeg_destroy_compress(&cinfo);
    free(buf);
    return -1;
  }
  jpeg_create_compress(&cinfo);
  // Baseline libjpeg-turbo behaviour instead of mozjpeg's default
  // "max compression" profile (trellis quantisation, scan optimisation),
  // which is several times slower; Huffman tables are still optimised.
  // The slow profile belongs to compressJpeg().
  jpeg_c_set_int_param(&cinfo, JINT_COMPRESS_PROFILE, JCP_FASTEST);
  jpeg_mem_dest(&cinfo, (unsigned char **)&buf, &buf_len);
  cinfo.image_width = width;
  cinfo.image_height = height;
  cinfo.input_components = channels;
  cinfo.in_color_space = channels == 1 ? JCS_GRAYSCALE : JCS_RGB;
  jpeg_set_defaults(&cinfo);
  jpeg_set_quality(&cinfo, quality, TRUE);
  cinfo.optimize_coding = TRUE;
  if (progressive) jpeg_simple_progression(&cinfo);
  cinfo.dct_method = JDCT_ISLOW;
  jpeg_start_compress(&cinfo, TRUE);
  size_t stride = (size_t)width * channels;
  while (cinfo.next_scanline < cinfo.image_height) {
    JSAMPROW rows[1] = {(JSAMPROW)(pixels + stride * cinfo.next_scanline)};
    jpeg_write_scanlines(&cinfo, rows, 1);
  }
  jpeg_finish_compress(&cinfo);
  jpeg_destroy_compress(&cinfo);
  *out = buf;
  *out_len = buf_len;
  return 0;
}

// Lossless transcoding (jpegtran): the DCT coefficients are copied into a
// new file written with mozjpeg's defaults (optimized Huffman tables,
// progressive scans), optionally with its scan optimization. No markers
// are copied, so metadata is dropped. The output is malloc'd.
int nzi_jpeg_transcode(const unsigned char *data, size_t len, int optimize_scans, unsigned char **out,
                       size_t *out_len, char *msg, size_t msg_len) {
  struct jpeg_decompress_struct src;
  struct jpeg_compress_struct dst;
  struct nzi_err err;
  unsigned char *volatile buf = NULL;
  unsigned long buf_len = 0;
  volatile int have_dst = 0;
  src.err = &err.pub;
  dst.err = &err.pub;
  init_err(&err, msg, msg_len);
  if (setjmp(err.jump)) {
    if (have_dst) jpeg_destroy_compress(&dst);
    jpeg_destroy_decompress(&src);
    free(buf);
    return -1;
  }
  jpeg_create_decompress(&src);
  jpeg_create_compress(&dst);
  have_dst = 1;
  jpeg_mem_src(&src, data, (unsigned long)len);
  jpeg_read_header(&src, TRUE);
  jvirt_barray_ptr *coefs = jpeg_read_coefficients(&src);
  jpeg_copy_critical_parameters(&src, &dst);
  if (optimize_scans) jpeg_c_set_bool_param(&dst, JBOOLEAN_OPTIMIZE_SCANS, TRUE);
  jpeg_c_set_int_param(&dst, JINT_DC_SCAN_OPT_MODE, 0);
  jpeg_mem_dest(&dst, (unsigned char **)&buf, &buf_len);
  jpeg_write_coefficients(&dst, coefs);
  jpeg_finish_compress(&dst);
  jpeg_finish_decompress(&src);
  jpeg_destroy_compress(&dst);
  jpeg_destroy_decompress(&src);
  *out = buf;
  *out_len = buf_len;
  return 0;
}

// Encodes 8-bit gray or RGB pixels with mozjpeg's default "max
// compression" profile (trellis quantization, progressive scans with scan
// optimization). The output is malloc'd.
int nzi_jpeg_encode_max(const unsigned char *pixels, unsigned width, unsigned height, int channels, int quality,
                        unsigned char **out, size_t *out_len, char *msg, size_t msg_len) {
  struct jpeg_compress_struct cinfo;
  struct nzi_err err;
  unsigned char *volatile buf = NULL;
  unsigned long buf_len = 0;
  cinfo.err = &err.pub;
  init_err(&err, msg, msg_len);
  if (setjmp(err.jump)) {
    jpeg_destroy_compress(&cinfo);
    free(buf);
    return -1;
  }
  jpeg_create_compress(&cinfo);
  jpeg_mem_dest(&cinfo, (unsigned char **)&buf, &buf_len);
  cinfo.image_width = width;
  cinfo.image_height = height;
  cinfo.input_components = channels;
  cinfo.in_color_space = channels == 1 ? JCS_GRAYSCALE : JCS_RGB;
  jpeg_set_defaults(&cinfo);
  jpeg_set_quality(&cinfo, quality, TRUE);
  jpeg_start_compress(&cinfo, TRUE);
  size_t stride = (size_t)width * channels;
  while (cinfo.next_scanline < cinfo.image_height) {
    JSAMPROW rows[1] = {(JSAMPROW)(pixels + stride * cinfo.next_scanline)};
    jpeg_write_scanlines(&cinfo, rows, 1);
  }
  jpeg_finish_compress(&cinfo);
  jpeg_destroy_compress(&cinfo);
  *out = buf;
  *out_len = buf_len;
  return 0;
}
