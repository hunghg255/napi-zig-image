/* Hand-written replacement for the header CMake generates: libjxl is a
 * static library inside the addon, so nothing is exported. */
#ifndef JXL_EXPORT_H
#define JXL_EXPORT_H
#define JXL_EXPORT
#define JXL_NO_EXPORT
#define JXL_DEPRECATED __attribute__((__deprecated__))
#endif
