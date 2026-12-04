// napi-zig-image: HarfBuzz as SVG text uses it (shaping, metrics, glyph
// outlines; variable fonts), passed as HB_CONFIG_OVERRIDE_H by build/svg.zig.
#ifndef HB_NZI_CONFIG_H
#define HB_NZI_CONFIG_H
#define HB_DISABLE_DEPRECATED
#define HB_NO_ATEXIT
#define HB_NO_BUFFER_MESSAGE
#define HB_NO_BUFFER_SERIALIZE
#define HB_NO_BUFFER_VERIFY
#define HB_NO_BITMAP
#define HB_NO_COLOR
#define HB_NO_PAINT
#define HB_NO_SVG
#define HB_NO_FACE_COLLECT_UNICODES
#define HB_NO_FALLBACK_SHAPE
#define HB_NO_GETENV
#define HB_NO_HINTING
#define HB_NO_LAYOUT_FEATURE_PARAMS
#define HB_NO_LAYOUT_COLLECT_GLYPHS
#define HB_NO_LAYOUT_RARELY_USED
#define HB_NO_LAYOUT_UNUSED
#define HB_NO_MATH
#define HB_NO_META
#define HB_NO_MMAP
#define HB_NO_NAME
#define HB_NO_OPEN
#define HB_NO_OT_FONT_GLYPH_NAMES
#define HB_NO_SETLOCALE
#define HB_NO_STYLE
#define HB_NO_SUBSET_DEPEND
#define HB_NO_VERTICAL
#define HB_NO_BEYOND_64K
// Locks: pthreads where there are (WASI threads included), else HarfBuzz's
// Windows critical sections; libc++'s std::mutex is not in the WASI build.
#if !defined(_WIN32) && !defined(HAVE_PTHREAD)
#define HAVE_PTHREAD 1
#endif
#endif
