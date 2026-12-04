/*
 * Hand-written replacement for the aom_config.h that libaom's CMake build
 * generates (napi-zig-image builds libaom with build.zig). The CONFIG_*
 * values are those of `cmake -DCONFIG_LIBYUV=0 -DENABLE_SVE=0
 * -DENABLE_SVE2=0` (plus CONFIG_PIC=1, CONFIG_WEBM_IO=0); the architecture
 * and platform values come from the compiler's predefined macros, so one
 * file serves every target. The run-time CPU dispatch tables
 * (config/*_rtcd.h) are per architecture, in arch/<arch>/config/.
 */
#ifndef AOM_CONFIG_H_
#define AOM_CONFIG_H_

#if defined(NZI_AOM_NO_SIMD)
#define AOM_ARCH_X86_64 0
#define AOM_ARCH_AARCH64 0
#elif defined(__x86_64__) || defined(_M_X64)
#define AOM_ARCH_X86_64 1
#define AOM_ARCH_AARCH64 0
#elif defined(__aarch64__) || defined(_M_ARM64)
#define AOM_ARCH_X86_64 0
#define AOM_ARCH_AARCH64 1
#else
#define AOM_ARCH_X86_64 0
#define AOM_ARCH_AARCH64 0
#endif
#define AOM_ARCH_ARM AOM_ARCH_AARCH64
#define AOM_ARCH_PPC 0
#define AOM_ARCH_RISCV 0
#define AOM_ARCH_X86 0

#define HAVE_MMX AOM_ARCH_X86_64
#define HAVE_SSE AOM_ARCH_X86_64
#define HAVE_SSE2 AOM_ARCH_X86_64
#define HAVE_SSE3 AOM_ARCH_X86_64
#define HAVE_SSSE3 AOM_ARCH_X86_64
#define HAVE_SSE4_1 AOM_ARCH_X86_64
#define HAVE_SSE4_2 AOM_ARCH_X86_64
#define HAVE_AVX AOM_ARCH_X86_64
#define HAVE_AVX2 AOM_ARCH_X86_64
#define HAVE_AVX512 0
#define HAVE_NEON AOM_ARCH_AARCH64
#define HAVE_ARM_CRC32 AOM_ARCH_AARCH64
#define HAVE_NEON_DOTPROD AOM_ARCH_AARCH64
#define HAVE_NEON_I8MM AOM_ARCH_AARCH64
#define HAVE_SVE 0
#define HAVE_SVE2 0
#define HAVE_RVV 0
#define HAVE_VSX 0

#define HAVE_FEXCEPT 0
#define HAVE_WXWIDGETS 0
#if defined(_WIN32)
#define HAVE_PTHREAD_H 0
#define HAVE_UNISTD_H 0
#else
#define HAVE_PTHREAD_H 1
#define HAVE_UNISTD_H 1
#endif
/* (aom_thread.c tests it with #ifdef: thread names are not needed.) */
#undef HAVE_PTHREAD_SETNAME_NP

#define CONFIG_ACCOUNTING 0
#define CONFIG_ANALYZER 0
#define CONFIG_AV1_DECODER 1
#define CONFIG_AV1_ENCODER 1
#define CONFIG_AV1_HIGHBITDEPTH 1
#define CONFIG_AV1_TEMPORAL_DENOISING 0
#define CONFIG_BIG_ENDIAN 0
#define CONFIG_BITRATE_ACCURACY 0
#define CONFIG_BITRATE_ACCURACY_BL 0
#define CONFIG_BITSTREAM_DEBUG 0
#define CONFIG_COEFFICIENT_RANGE_CHECKING 0
#define CONFIG_COLLECT_COMPONENT_TIMING 0
#define CONFIG_COLLECT_PARTITION_STATS 0
#define CONFIG_COLLECT_RD_STATS 0
#define CONFIG_CWG_C013 0
#define CONFIG_CWG_E050 0
#define CONFIG_DEBUG 0
#define CONFIG_DENOISE 1
#define CONFIG_DISABLE_FULL_PIXEL_SPLIT_8X8 1
#define CONFIG_ENTROPY_STATS 0
#define CONFIG_EXCLUDE_SIMD_MISMATCH 0
#define CONFIG_FPMT_TEST 0
#define CONFIG_GCC 1
#define CONFIG_GCOV 0
#define CONFIG_GPROF 0
#define CONFIG_HIGHWAY 0
#define CONFIG_INSPECTION 0
#define CONFIG_INTERNAL_STATS 0
#define CONFIG_INTER_STATS_ONLY 0
#define CONFIG_LIBVMAF_PSNR_PEAK 1
#define CONFIG_LIBYUV 0
#define CONFIG_MAX_DECODE_PROFILE 2
#define CONFIG_MISMATCH_DEBUG 0
#if defined(__wasi__)
/* napi-zig-image: WASI's libc has no pthread_create (wasm threads are the host's). */
#define CONFIG_MULTITHREAD 0
#else
#define CONFIG_MULTITHREAD 1
#endif
#define CONFIG_NN_V2 0
#define CONFIG_NORMAL_TILE_MODE 0
#define CONFIG_OPTICAL_FLOW_API 0
#define CONFIG_OS_SUPPORT 1
#define CONFIG_OUTPUT_FRAME_SIZE 0
#define CONFIG_PARTITION_SEARCH_ORDER 0
#define CONFIG_PIC 1
#define CONFIG_QUANT_MATRIX 1
#define CONFIG_RATECTRL_LOG 0
#define CONFIG_RD_COMMAND 0
#define CONFIG_RD_DEBUG 0
#define CONFIG_REALTIME_ONLY 0
#define CONFIG_RT_ML_PARTITIONING 0
#define CONFIG_RUNTIME_CPU_DETECT 1
#define CONFIG_SALIENCY_MAP 0
#define CONFIG_SHARED 0
#define CONFIG_SIZE_LIMIT 0
#define CONFIG_SPEED_STATS 0
#define CONFIG_TFLITE 0
#define CONFIG_THREE_PASS 0
#define CONFIG_TUNE_BUTTERAUGLI 0
#define CONFIG_TUNE_VMAF 0
#define CONFIG_WEBM_IO 0
#define DECODE_HEIGHT_LIMIT 0
#define DECODE_WIDTH_LIMIT 0
#define FORCE_HIGHBITDEPTH_DECODING 0
#define STATIC_LINK_JXL 0
#endif  // AOM_CONFIG_H_
