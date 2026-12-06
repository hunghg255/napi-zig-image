// JPEG XL decode through libjxl, with the semantics upstream's `jxl.rs`
// gives the jxl-rs decoder: the first displayed frame, the orientation
// applied, straight alpha, 8-bit output for files with <= 8 bits per sample
// and 16-bit otherwise, and every colour space but sRGB converted to sRGB.
// PQ and HLG colour enums are left in their own space (as u16 or f32 codes)
// for the tone mapping in src/jxl_hdr.zig. Declared in src/jxl.zig.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <jxl/cms.h>
#include <jxl/decode.h>
#include <jxl/parallel_runner.h>

// src/jxl_runner.zig: a thread pool (in place on WebAssembly).
JxlParallelRetCode nzi_jxl_parallel_runner(void *runner_opaque, void *jpegxl_opaque, JxlParallelRunInit init,
                                           JxlParallelRunFunction func, uint32_t start_range, uint32_t end_range);

// Same limits as upstream (`jxl.rs`).
#define NZI_JXL_MAX_OUTPUT_BYTES ((uint64_t)512 * 1024 * 1024)
#define NZI_JXL_SAMPLE_LIMIT ((uint64_t)3 * 134217728)

enum { NZI_JXL_OK = 0, NZI_JXL_ERROR = -1, NZI_JXL_NOMEM = -3 };
enum { NZI_JXL_HDR_NONE = 0, NZI_JXL_HDR_PQ = 1, NZI_JXL_HDR_HLG = 2 };

typedef struct {
  // Interleaved samples (malloc'd): `channels` per pixel, `sample_bytes`
  // (1 = u8, 2 = u16, 4 = f32) per sample, native endian.
  void *pixels;
  uint32_t width, height;
  int channels;
  int sample_bytes;
  // PQ / HLG enum left for the tone mapping (the pixels are its codes).
  int hdr;
  // The file had <= 8 bits per sample: the tone mapped result goes back to 8 bits.
  int hdr_from_u8;
  int gray;
  int xyb;
  float intensity_target;
  double white_xy[2];
  double primaries_xy[6];
} NziJxlImage;

static void set_msg(char *msg, size_t msg_len, const char *text) {
  if (msg_len == 0) return;
  snprintf(msg, msg_len, "%s", text);
}

static int fail(JxlDecoder *dec, char *msg, size_t msg_len, const char *text) {
  if (dec) JxlDecoderDestroy(dec);
  set_msg(msg, msg_len, text);
  return NZI_JXL_ERROR;
}

// `width * height * channels * bytes` within MAX_OUTPUT_BYTES (u64 maths:
// the factors are at most 2^30, 2^30, 4 and 4).
static int fits(uint64_t w, uint64_t h, uint64_t channels, uint64_t bytes) {
  return w * h * channels * bytes <= NZI_JXL_MAX_OUTPUT_BYTES;
}

// sRGB, or gray with the sRGB curve: no conversion (`jxl.rs` `is_srgb`).
static int is_srgb(const JxlColorEncoding *c) {
  if (c->color_space == JXL_COLOR_SPACE_GRAY) return c->transfer_function == JXL_TRANSFER_FUNCTION_SRGB;
  return c->color_space == JXL_COLOR_SPACE_RGB && c->white_point == JXL_WHITE_POINT_D65 &&
         c->primaries == JXL_PRIMARIES_SRGB && c->transfer_function == JXL_TRANSFER_FUNCTION_SRGB;
}

// The next subscribed event (or an error / a request).
static JxlDecoderStatus next_event(JxlDecoder *dec) { return JxlDecoderProcessInput(dec); }

int nzi_jxl_decode(const uint8_t *data, size_t len, NziJxlImage *out, char *msg, size_t msg_len) {
  memset(out, 0, sizeof(*out));
  JxlDecoder *dec = JxlDecoderCreate(NULL);
  if (!dec) return NZI_JXL_NOMEM;
  if (JxlDecoderSubscribeEvents(dec, JXL_DEC_BASIC_INFO | JXL_DEC_COLOR_ENCODING | JXL_DEC_FULL_IMAGE) != JXL_DEC_SUCCESS ||
      JxlDecoderSetUnpremultiplyAlpha(dec, JXL_TRUE) != JXL_DEC_SUCCESS ||
      JxlDecoderSetCms(dec, *JxlGetDefaultCms()) != JXL_DEC_SUCCESS ||
#ifndef __wasm__
      JxlDecoderSetParallelRunner(dec, nzi_jxl_parallel_runner, NULL) != JXL_DEC_SUCCESS ||
#endif
      JxlDecoderSetInput(dec, data, len) != JXL_DEC_SUCCESS)
    return fail(dec, msg, msg_len, "cannot set up the decoder");
  // (The input is not closed: libjxl then reports a cut-off file as
  // needing more input rather than as an error, which is what jxl-rs says.)

  // The first event is the basic info (image header).
  JxlDecoderStatus status = next_event(dec);
  if (status == JXL_DEC_NEED_MORE_INPUT) return fail(dec, msg, msg_len, "truncated input");
  if (status != JXL_DEC_BASIC_INFO) return fail(dec, msg, msg_len, "invalid JPEG XL codestream");
  JxlBasicInfo info;
  if (JxlDecoderGetBasicInfo(dec, &info) != JXL_DEC_SUCCESS) return fail(dec, msg, msg_len, "missing basic info");

  // jxl-rs' sample limit: max(w, 16) * h * (3 + extra channels) samples of
  // the coded (not yet oriented) image, checked before anything is allocated.
  uint64_t coded_w = info.orientation > 4 ? info.ysize : info.xsize;
  uint64_t coded_h = info.orientation > 4 ? info.xsize : info.ysize;
  if ((coded_w < 16 ? 16 : coded_w) * coded_h * (3 + (uint64_t)info.num_extra_channels) >= NZI_JXL_SAMPLE_LIMIT) {
    char text[96];
    snprintf(text, sizeof text, "Image size too large: %llux%llu", (unsigned long long)coded_w, (unsigned long long)coded_h);
    return fail(dec, msg, msg_len, text);
  }
  int has_alpha = 0;
  for (uint32_t i = 0; i < info.num_extra_channels; i++) {
    JxlExtraChannelInfo ec;
    if (JxlDecoderGetExtraChannelInfo(dec, i, &ec) != JXL_DEC_SUCCESS) return fail(dec, msg, msg_len, "missing extra channel info");
    // A CMYK file keeps K in a Black extra channel: RGB output would drop it.
    if (ec.type == JXL_CHANNEL_BLACK) return fail(dec, msg, msg_len, "CMYK JPEG XL is not supported");
    if (ec.type == JXL_CHANNEL_ALPHA) has_alpha = 1;
  }
  const uint64_t width = info.xsize, height = info.ysize;
  const int gray = info.num_color_channels == 1;
  const int is_float = info.exponent_bits_per_sample > 0;
  const int sixteen_bit = is_float || info.bits_per_sample > 8;
  const int xyb = !info.uses_original_profile;
  const int decoded_channels = (gray ? 1 : 3) + has_alpha;

  status = next_event(dec);
  if (status == JXL_DEC_NEED_MORE_INPUT) return fail(dec, msg, msg_len, "truncated input");
  if (status != JXL_DEC_COLOR_ENCODING) return fail(dec, msg, msg_len, "invalid JPEG XL codestream");

  // The colour space of the pixels the decoder writes by default: the
  // original one, or linear sRGB for an XYB file with an ICC profile.
  JxlColorEncoding enc;
  const int is_enum = JxlDecoderGetColorAsEncodedProfile(dec, JXL_COLOR_PROFILE_TARGET_DATA, &enc) == JXL_DEC_SUCCESS;
  int hdr = NZI_JXL_HDR_NONE;
  if (is_enum && (enc.color_space == JXL_COLOR_SPACE_RGB || enc.color_space == JXL_COLOR_SPACE_GRAY)) {
    if (enc.transfer_function == JXL_TRANSFER_FUNCTION_PQ) hdr = NZI_JXL_HDR_PQ;
    if (enc.transfer_function == JXL_TRANSFER_FUNCTION_HLG) hdr = NZI_JXL_HDR_HLG;
  }
  const int convert = hdr == NZI_JXL_HDR_NONE && !(is_enum && is_srgb(&enc));
  if (convert) {
    // Everything else goes to sRGB through libjxl's colour management
    // (skcms), in float, clipped only when the samples are written: as
    // upstream does with moxcms for float files. Gray is converted to gray
    // sRGB (libjxl's CMS stage does not mix gray and colour), then becomes
    // RGB below, as upstream's gray -> sRGB conversion gives it.
    JxlColorEncoding srgb;
    memset(&srgb, 0, sizeof srgb);
    srgb.color_space = gray ? JXL_COLOR_SPACE_GRAY : JXL_COLOR_SPACE_RGB;
    srgb.white_point = JXL_WHITE_POINT_D65;
    srgb.primaries = JXL_PRIMARIES_SRGB;
    srgb.transfer_function = JXL_TRANSFER_FUNCTION_SRGB;
    srgb.rendering_intent = JXL_RENDERING_INTENT_RELATIVE;
    if (JxlDecoderSetOutputColorProfile(dec, &srgb, NULL, 0) != JXL_DEC_SUCCESS)
      return fail(dec, msg, msg_len, "cannot convert to sRGB");
  }
  const int out_channels = gray && convert ? decoded_channels + 2 : decoded_channels;
  const int bytes = sixteen_bit ? 2 : 1;
  // Upstream: PQ / HLG float and XYB files are decoded as f32 (their codes
  // can be outside [0, 1]) when that buffer fits, other PQ / HLG as u16.
  int sample_bytes = bytes;
  if (hdr) sample_bytes = (is_float || xyb) && fits(width, height, decoded_channels, 4) ? 4 : 2;
  if (!fits(width, height, out_channels, bytes) || !fits(width, height, out_channels, sample_bytes)) {
    char text[128];
    snprintf(text, sizeof text, "image too large: %llux%llu needs more than %llu MiB", (unsigned long long)width,
             (unsigned long long)height, (unsigned long long)(NZI_JXL_MAX_OUTPUT_BYTES >> 20));
    return fail(dec, msg, msg_len, text);
  }

  JxlPixelFormat format = {(uint32_t)decoded_channels,
                           sample_bytes == 4   ? JXL_TYPE_FLOAT
                           : sample_bytes == 2 ? JXL_TYPE_UINT16
                                               : JXL_TYPE_UINT8,
                           JXL_NATIVE_ENDIAN, 0};
  size_t buffer_len = (size_t)(width * height * decoded_channels * sample_bytes);
  void *pixels = NULL;
  for (;;) {
    status = next_event(dec);
    if (status == JXL_DEC_NEED_IMAGE_OUT_BUFFER) {
      if (pixels) continue;
      size_t needed = 0;
      if (JxlDecoderImageOutBufferSize(dec, &format, &needed) != JXL_DEC_SUCCESS || needed != buffer_len) {
        return fail(dec, msg, msg_len, "decoded buffer size mismatch");
      }
      pixels = malloc(buffer_len ? buffer_len : 1);
      if (!pixels) {
        JxlDecoderDestroy(dec);
        return NZI_JXL_NOMEM;
      }
      if (JxlDecoderSetImageOutBuffer(dec, &format, pixels, buffer_len) != JXL_DEC_SUCCESS) {
        free(pixels);
        return fail(dec, msg, msg_len, "cannot set the output buffer");
      }
    } else if (status == JXL_DEC_FULL_IMAGE) {
      // The first displayed frame (animations: later frames are never decoded).
      break;
    } else {
      free(pixels);
      return fail(dec, msg, msg_len, status == JXL_DEC_NEED_MORE_INPUT ? "truncated input" : "invalid JPEG XL codestream");
    }
  }
  JxlDecoderDestroy(dec);

  if (out_channels != decoded_channels) {
    // Converted gray (+ alpha) -> RGB (+ alpha).
    const size_t n = (size_t)(width * height);
    void *rgb = malloc(n * out_channels * sample_bytes ? n * out_channels * sample_bytes : 1);
    if (!rgb) {
      free(pixels);
      return NZI_JXL_NOMEM;
    }
    for (size_t i = 0; i < n; i++) {
      const uint8_t *src = (const uint8_t *)pixels + i * decoded_channels * sample_bytes;
      uint8_t *dst = (uint8_t *)rgb + i * out_channels * sample_bytes;
      for (int c = 0; c < 3; c++) memcpy(dst + c * sample_bytes, src, sample_bytes);
      if (has_alpha) memcpy(dst + 3 * sample_bytes, src + sample_bytes, sample_bytes);
    }
    free(pixels);
    pixels = rgb;
  }

  out->pixels = pixels;
  out->width = (uint32_t)width;
  out->height = (uint32_t)height;
  out->channels = out_channels;
  out->sample_bytes = sample_bytes;
  out->hdr = hdr;
  out->hdr_from_u8 = hdr && !sixteen_bit;
  out->gray = gray;
  out->xyb = xyb;
  out->intensity_target = info.intensity_target;
  if (hdr) {
    out->white_xy[0] = enc.white_point_xy[0];
    out->white_xy[1] = enc.white_point_xy[1];
    out->primaries_xy[0] = enc.primaries_red_xy[0];
    out->primaries_xy[1] = enc.primaries_red_xy[1];
    out->primaries_xy[2] = enc.primaries_green_xy[0];
    out->primaries_xy[3] = enc.primaries_green_xy[1];
    out->primaries_xy[4] = enc.primaries_blue_xy[0];
    out->primaries_xy[5] = enc.primaries_blue_xy[1];
  }
  return NZI_JXL_OK;
}
