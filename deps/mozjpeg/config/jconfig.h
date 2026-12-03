/* Hand-written for napi-zig-image (replaces CMake's jconfig.h.in output).
 * mozjpeg 4.1.5, libjpeg v6b API, 8-bit samples. WITH_SIMD is passed on the
 * compiler command line by build.zig when the SIMD extensions are built. */
#define JPEG_LIB_VERSION  62
#define LIBJPEG_TURBO_VERSION  4.1.5
#define LIBJPEG_TURBO_VERSION_NUMBER  4001005
/* Arithmetic decoding (rare, but valid JPEG); no arithmetic encoding. */
#define D_ARITH_CODING_SUPPORTED 1
#define MEM_SRCDST_SUPPORTED 1
#define BITS_IN_JSAMPLE  8
