/* Hand-written for napi-zig-image (replaces CMake's jconfigint.h.in output). */
#define BUILD  "napi-zig-image"
#undef inline
#define INLINE  __inline__ __attribute__((always_inline))
#define THREAD_LOCAL  __thread
#define PACKAGE_NAME  "mozjpeg"
#define VERSION  "4.1.5"
/* Clang predefines these for every target, so one file serves all of them. */
#define SIZEOF_SIZE_T  __SIZEOF_SIZE_T__
#if __SIZEOF_LONG__ == __SIZEOF_SIZE_T__
#define HAVE_BUILTIN_CTZL
#endif
#if defined(__has_attribute)
#if __has_attribute(fallthrough)
#define FALLTHROUGH  __attribute__((fallthrough));
#else
#define FALLTHROUGH
#endif
#else
#define FALLTHROUGH
#endif
