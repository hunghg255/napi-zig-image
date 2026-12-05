#include "plutovg-private.h"
#include "plutovg-utils.h"

#include <assert.h>
#include <limits.h>
#include <string.h>

#define COLOR_TABLE_SIZE 1024
typedef struct {
    plutovg_matrix_t matrix;
    plutovg_spread_method_t spread;
    uint32_t colortable[COLOR_TABLE_SIZE];
    union {
        struct {
            float x1, y1;
            float x2, y2;
        } linear;
        struct {
            float cx, cy, cr;
            float fx, fy, fr;
        } radial;
    } values;
} gradient_data_t;

typedef struct {
    plutovg_matrix_t matrix;
    uint8_t* data;
    int width;
    int height;
    int stride;
    int const_alpha;
    float max_x; /* napi-zig-image: the largest x and y below width and height */
    float max_y;
} texture_data_t;

typedef struct {
    float dx;
    float dy;
    float l;
    float off;
} linear_gradient_values_t;

typedef struct {
    float dx;
    float dy;
    float dr;
    float sqrfr;
    float a;
    bool extended;
} radial_gradient_values_t;

static inline uint32_t premultiply_color_with_opacity(const plutovg_color_t* color, float opacity)
{
    uint32_t alpha = lroundf(color->a * opacity * 255);
    uint32_t pr = lroundf(color->r * alpha);
    uint32_t pg = lroundf(color->g * alpha);
    uint32_t pb = lroundf(color->b * alpha);
    return (alpha << 24) | (pr << 16) | (pg << 8) | (pb);
}

static inline uint32_t INTERPOLATE_PIXEL_255(uint32_t x, uint32_t a, uint32_t y, uint32_t b)
{
    uint32_t t = (x & 0xff00ff) * a + (y & 0xff00ff) * b;
    t = (t + ((t >> 8) & 0xff00ff) + 0x800080) >> 8;
    t &= 0xff00ff;

    x = ((x >> 8) & 0xff00ff) * a + ((y >> 8) & 0xff00ff) * b;
    x = (x + ((x >> 8) & 0xff00ff) + 0x800080);
    x &= 0xff00ff00;
    x |= t;
    return x;
}

static inline uint32_t INTERPOLATE_PIXEL_256(uint32_t x, uint32_t a, uint32_t y, uint32_t b)
{
    uint32_t t = (x & 0xff00ff) * a + (y & 0xff00ff) * b;
    t >>= 8;
    t &= 0xff00ff;

    x = ((x >> 8) & 0xff00ff) * a + ((y >> 8) & 0xff00ff) * b;
    x &= 0xff00ff00;
    x |= t;
    return x;
}

static inline uint32_t BYTE_MUL(uint32_t x, uint32_t a)
{
    uint32_t t = (x & 0xff00ff) * a;
    t = (t + ((t >> 8) & 0xff00ff) + 0x800080) >> 8;
    t &= 0xff00ff;

    x = ((x >> 8) & 0xff00ff) * a;
    x = (x + ((x >> 8) & 0xff00ff) + 0x800080);
    x &= 0xff00ff00;
    x |= t;
    return x;
}

/* napi-zig-image: source-over of 8 pixels at a time, with GCC/Clang vector
   types (SSE2 / NEON / wasm SIMD128). Each channel is computed as BYTE_MUL
   does (its two 16-bit halves never carry into each other), and the sum is
   the same 32-bit addition, so the results are identical. */
typedef uint32_t pvg_u32x8 __attribute__((vector_size(32)));
typedef uint16_t pvg_u16x32 __attribute__((vector_size(64)));
typedef uint8_t pvg_u8x32 __attribute__((vector_size(32)));

static inline pvg_u8x32 pvg_load8(const uint32_t* p)
{
    pvg_u8x32 v;
    memcpy(&v, p, sizeof(v));
    return v;
}

/* BYTE_MUL of each channel by the 16-bit factor of its lane (0..255). */
static inline pvg_u8x32 pvg_byte_mul8(pvg_u8x32 x, pvg_u16x32 a)
{
    pvg_u16x32 t = __builtin_convertvector(x, pvg_u16x32) * a;
    t = (t + (t >> 8) + 0x80) >> 8;
    return __builtin_convertvector(t, pvg_u8x32);
}

/* 255 - alpha of each pixel, in the lanes of its four channels. */
static inline pvg_u16x32 pvg_inv_alpha8(pvg_u8x32 s)
{
    pvg_u8x32 a = __builtin_shufflevector(s, s, 3, 3, 3, 3, 7, 7, 7, 7, 11, 11, 11, 11, 15, 15, 15, 15,
                                          19, 19, 19, 19, 23, 23, 23, 23, 27, 27, 27, 27, 31, 31, 31, 31);
    return 255 - __builtin_convertvector(a, pvg_u16x32);
}

/* dest = s + BYTE_MUL(dest, 255 - alpha(s)) for 8 pixels. */
static inline void pvg_source_over8(uint32_t* dest, pvg_u8x32 s)
{
    pvg_u32x8 r = (pvg_u32x8)s + (pvg_u32x8)pvg_byte_mul8(pvg_load8(dest), pvg_inv_alpha8(s));
    memcpy(dest, &r, sizeof(r));
}

#ifdef __SSE2__

#include <emmintrin.h>

void plutovg_memfill32(unsigned int* dest, int length, unsigned int value)
{
    __m128i vector_data = _mm_set_epi32(value, value, value, value);
    while(length && ((uintptr_t)dest & 0xf)) {
        *dest++ = value;
        length--;
    }

    while(length >= 32) {
        _mm_store_si128((__m128i*)(dest), vector_data);
        _mm_store_si128((__m128i*)(dest + 4), vector_data);
        _mm_store_si128((__m128i*)(dest + 8), vector_data);
        _mm_store_si128((__m128i*)(dest + 12), vector_data);
        _mm_store_si128((__m128i*)(dest + 16), vector_data);
        _mm_store_si128((__m128i*)(dest + 20), vector_data);
        _mm_store_si128((__m128i*)(dest + 24), vector_data);
        _mm_store_si128((__m128i*)(dest + 28), vector_data);

        dest += 32;
        length -= 32;
    }

    if(length >= 16) {
        _mm_store_si128((__m128i*)(dest), vector_data);
        _mm_store_si128((__m128i*)(dest + 4), vector_data);
        _mm_store_si128((__m128i*)(dest + 8), vector_data);
        _mm_store_si128((__m128i*)(dest + 12), vector_data);

        dest += 16;
        length -= 16;
    }

    if(length >= 8) {
        _mm_store_si128((__m128i*)(dest), vector_data);
        _mm_store_si128((__m128i*)(dest + 4), vector_data);

        dest += 8;
        length -= 8;
    }

    if(length >= 4) {
        _mm_store_si128((__m128i*)(dest), vector_data);

        dest += 4;
        length -= 4;
    }

    while(length) {
        *dest++ = value;
        length--;
    }
}

#else

void plutovg_memfill32(unsigned int* dest, int length, unsigned int value)
{
    while(length--) {
        *dest++ = value;
    }
}

#endif // __SSE2__

static inline int gradient_clamp(const gradient_data_t* gradient, int ipos)
{
    if(gradient->spread == PLUTOVG_SPREAD_METHOD_REPEAT) {
        ipos = ipos % COLOR_TABLE_SIZE;
        ipos = ipos < 0 ? COLOR_TABLE_SIZE + ipos : ipos;
    } else if(gradient->spread == PLUTOVG_SPREAD_METHOD_REFLECT) {
        const int limit = COLOR_TABLE_SIZE * 2;
        ipos = ipos % limit;
        ipos = ipos < 0 ? limit + ipos : ipos;
        ipos = ipos >= COLOR_TABLE_SIZE ? limit - 1 - ipos : ipos;
    } else {
        if(ipos < 0) {
            ipos = 0;
        } else if(ipos >= COLOR_TABLE_SIZE) {
            ipos = COLOR_TABLE_SIZE - 1;
        }
    }

    return ipos;
}

#define FIXPT_BITS 8
#define FIXPT_SIZE (1 << FIXPT_BITS)
static inline uint32_t gradient_pixel_fixed(const gradient_data_t* gradient, int fixed_pos)
{
    int ipos = (fixed_pos + (FIXPT_SIZE / 2)) >> FIXPT_BITS;
    return gradient->colortable[gradient_clamp(gradient, ipos)];
}

static inline uint32_t gradient_pixel(const gradient_data_t* gradient, float pos)
{
    int ipos = (int)(pos * (COLOR_TABLE_SIZE - 1) + 0.5f);
    return gradient->colortable[gradient_clamp(gradient, ipos)];
}

static void fetch_linear_gradient(uint32_t* buffer, const linear_gradient_values_t* v, const gradient_data_t* gradient, int y, int x, int length)
{
    float t, inc;
    float rx = 0, ry = 0;

    if(v->l == 0.f) {
        t = inc = 0;
    } else {
        rx = gradient->matrix.c * (y + 0.5f) + gradient->matrix.a * (x + 0.5f) + gradient->matrix.e;
        ry = gradient->matrix.d * (y + 0.5f) + gradient->matrix.b * (x + 0.5f) + gradient->matrix.f;
        t = v->dx * rx + v->dy * ry + v->off;
        inc = v->dx * gradient->matrix.a + v->dy * gradient->matrix.b;
        t *= (COLOR_TABLE_SIZE - 1);
        inc *= (COLOR_TABLE_SIZE - 1);
    }

    const uint32_t* end = buffer + length;
    if(inc > -1e-5f && inc < 1e-5f) {
        plutovg_memfill32(buffer, length, gradient_pixel_fixed(gradient, (int)(t * FIXPT_SIZE)));
    } else {
        if(t + inc * length < (float)(INT_MAX >> (FIXPT_BITS + 1)) && t + inc * length > (float)(INT_MIN >> (FIXPT_BITS + 1))) {
            int t_fixed = (int)(t * FIXPT_SIZE);
            int inc_fixed = (int)(inc * FIXPT_SIZE);
            if(gradient->spread == PLUTOVG_SPREAD_METHOD_PAD) {
                /* (gradient_pixel_fixed with the clamp of the pad mode) */
                const uint32_t* table = gradient->colortable;
                while(buffer < end) {
                    int ipos = (t_fixed + (FIXPT_SIZE / 2)) >> FIXPT_BITS;
                    ipos = ipos < 0 ? 0 : ipos;
                    ipos = ipos > COLOR_TABLE_SIZE - 1 ? COLOR_TABLE_SIZE - 1 : ipos;
                    *buffer++ = table[ipos];
                    t_fixed += inc_fixed;
                }
            } else {
                while(buffer < end) {
                    *buffer = gradient_pixel_fixed(gradient, t_fixed);
                    t_fixed += inc_fixed;
                    ++buffer;
                }
            }
        } else {
            while(buffer < end) {
                *buffer = gradient_pixel(gradient, t / COLOR_TABLE_SIZE);
                t += inc;
                ++buffer;
            }
        }
    }
}

static void fetch_radial_gradient(uint32_t* buffer, const radial_gradient_values_t* v, const gradient_data_t* gradient, int y, int x, int length)
{
    if(v->a == 0.f) {
        plutovg_memfill32(buffer, length, 0);
        return;
    }

    float rx = gradient->matrix.c * (y + 0.5f) + gradient->matrix.e + gradient->matrix.a * (x + 0.5f);
    float ry = gradient->matrix.d * (y + 0.5f) + gradient->matrix.f + gradient->matrix.b * (x + 0.5f);

    rx -= gradient->values.radial.fx;
    ry -= gradient->values.radial.fy;

    float inv_a = 1.f / (2.f * v->a);
    float delta_rx = gradient->matrix.a;
    float delta_ry = gradient->matrix.b;

    float b = 2 * (v->dr * gradient->values.radial.fr + rx * v->dx + ry * v->dy);
    float delta_b = 2 * (delta_rx * v->dx + delta_ry * v->dy);
    float b_delta_b = 2 * b * delta_b;
    float delta_b_delta_b = 2 * delta_b * delta_b;

    float bb = b * b;
    float delta_bb = delta_b * delta_b;

    b *= inv_a;
    delta_b *= inv_a;

    float rxrxryry = rx * rx + ry * ry;
    float delta_rxrxryry = delta_rx * delta_rx + delta_ry * delta_ry;
    float rx_plus_ry = 2 * (rx * delta_rx + ry * delta_ry);
    float delta_rx_plus_ry = 2 * delta_rxrxryry;

    inv_a *= inv_a;

    float det = (bb - 4 * v->a * (v->sqrfr - rxrxryry)) * inv_a;
    float delta_det = (b_delta_b + delta_bb + 4 * v->a * (rx_plus_ry + delta_rxrxryry)) * inv_a;
    float delta_delta_det = (delta_b_delta_b + 4 * v->a * delta_rx_plus_ry) * inv_a;

    const uint32_t* end = buffer + length;
    if(v->extended) {
        while(buffer < end) {
            uint32_t result = 0;
            if(det >= 0) {
                float w = sqrtf(det) - b;
                if(gradient->values.radial.fr + v->dr * w >= 0) {
                    result = gradient_pixel(gradient, w);
                }
            }

            *buffer = result;
            det += delta_det;
            delta_det += delta_delta_det;
            b += delta_b;
            ++buffer;
        }
    } else {
        while(buffer < end) {
            *buffer++ = gradient_pixel(gradient, sqrtf(det) - b);
            det += delta_det;
            delta_det += delta_delta_det;
            b += delta_b;
        }
    }
}

static void composition_solid_clear(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        plutovg_memfill32(dest, length, 0);
    } else {
        uint32_t ialpha = 255 - const_alpha;
        for(int i = 0; i < length; i++) {
            dest[i] = BYTE_MUL(dest[i], ialpha);
        }
    }
}

static void composition_solid_source(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        plutovg_memfill32(dest, length, color);
    } else {
        uint32_t ialpha = 255 - const_alpha;
        color = BYTE_MUL(color, const_alpha);
        for(int i = 0; i < length; i++) {
            dest[i] = color + BYTE_MUL(dest[i], ialpha);
        }
    }
}

static void composition_solid_destination(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
}

static void composition_solid_source_over(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    if(const_alpha != 255)
        color = BYTE_MUL(color, const_alpha);
    uint32_t ialpha = 255 - plutovg_alpha(color);
    int i = 0;
    if(length >= 8) {
        pvg_u16x32 ia = (pvg_u16x32){} + (uint16_t)ialpha;
        pvg_u32x8 c = (pvg_u32x8){} + color;
        for(; i + 8 <= length; i += 8) {
            pvg_u32x8 r = c + (pvg_u32x8)pvg_byte_mul8(pvg_load8(dest + i), ia);
            memcpy(dest + i, &r, sizeof(r));
        }
    }

    for(; i < length; i++) {
        dest[i] = color + BYTE_MUL(dest[i], ialpha);
    }
}

static void composition_solid_destination_over(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    if(const_alpha != 255)
        color = BYTE_MUL(color, const_alpha);
    for(int i = 0; i < length; i++) {
        uint32_t d = dest[i];
        dest[i] = d + BYTE_MUL(color, plutovg_alpha(~d));
    }
}

static void composition_solid_source_in(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        for(int i = 0; i < length; i++) {
            dest[i] = BYTE_MUL(color, plutovg_alpha(dest[i]));
        }
    } else {
        color = BYTE_MUL(color, const_alpha);
        uint32_t cia = 255 - const_alpha;
        for(int i = 0; i < length; i++) {
            uint32_t d = dest[i];
            dest[i] = INTERPOLATE_PIXEL_255(color, plutovg_alpha(d), d, cia);
        }
    }
}

static void composition_solid_destination_in(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    uint32_t a = plutovg_alpha(color);
    if(const_alpha != 255)
        a = BYTE_MUL(a, const_alpha) + 255 - const_alpha;
    for(int i = 0; i < length; i++) {
        dest[i] = BYTE_MUL(dest[i], a);
    }
}

static void composition_solid_source_out(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        for(int i = 0; i < length; i++) {
            dest[i] = BYTE_MUL(color, plutovg_alpha(~dest[i]));
        }
    } else {
        color = BYTE_MUL(color, const_alpha);
        uint32_t cia = 255 - const_alpha;
        for(int i = 0; i < length; i++) {
            uint32_t d = dest[i];
            dest[i] = INTERPOLATE_PIXEL_255(color, plutovg_alpha(~d), d, cia);
        }
    }
}

static void composition_solid_destination_out(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    uint32_t a = plutovg_alpha(~color);
    if(const_alpha != 255)
        a = BYTE_MUL(a, const_alpha) + 255 - const_alpha;
    for(int i = 0; i < length; i++) {
        dest[i] = BYTE_MUL(dest[i], a);
    }
}

static void composition_solid_source_atop(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    if(const_alpha != 255)
        color = BYTE_MUL(color, const_alpha);
    uint32_t sia = plutovg_alpha(~color);
    for(int i = 0; i < length; i++) {
        uint32_t d = dest[i];
        dest[i] = INTERPOLATE_PIXEL_255(color, plutovg_alpha(d), d, sia);
    }
}

static void composition_solid_destination_atop(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    uint32_t a = plutovg_alpha(color);
    if(const_alpha != 255) {
        color = BYTE_MUL(color, const_alpha);
        a = plutovg_alpha(color) + 255 - const_alpha;
    }

    for(int i = 0; i < length; i++) {
        uint32_t d = dest[i];
        dest[i] = INTERPOLATE_PIXEL_255(d, a, color, plutovg_alpha(~d));
    }
}

static void composition_solid_xor(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    if(const_alpha != 255)
        color = BYTE_MUL(color, const_alpha);
    uint32_t sia = plutovg_alpha(~color);
    for(int i = 0; i < length; i++) {
        uint32_t d = dest[i];
        dest[i] = INTERPOLATE_PIXEL_255(color, plutovg_alpha(~d), d, sia);
    }
}


// napi-zig-image: blend modes, in floats on premultiplied colors, with the
// formulas of tiny-skia's high-precision pipeline (Skia's).
static inline float bm_inv(float v) { return 1.f - v; }

static inline float bm_separable(int op, float s, float d, float sa, float da)
{
    switch(op) {
    case PLUTOVG_OPERATOR_MULTIPLY: return s * bm_inv(da) + d * bm_inv(sa) + s * d;
    case PLUTOVG_OPERATOR_SCREEN: return s + d - s * d;
    case PLUTOVG_OPERATOR_DARKEN: return s + d - fmaxf(s * da, d * sa);
    case PLUTOVG_OPERATOR_LIGHTEN: return s + d - fminf(s * da, d * sa);
    case PLUTOVG_OPERATOR_DIFFERENCE: return s + d - 2.f * fminf(s * da, d * sa);
    case PLUTOVG_OPERATOR_EXCLUSION: return s + d - 2.f * s * d;
    case PLUTOVG_OPERATOR_COLOR_BURN:
        if(d == da) return d + s * bm_inv(da);
        if(s == 0.f) return d * bm_inv(sa);
        return sa * (da - fminf(da, (da - d) * sa / s)) + s * bm_inv(da) + d * bm_inv(sa);
    case PLUTOVG_OPERATOR_COLOR_DODGE:
        if(d == 0.f) return s * bm_inv(da);
        if(s == sa) return s + d * bm_inv(sa);
        return sa * fminf(da, (d * sa) / (sa - s)) + s * bm_inv(da) + d * bm_inv(sa);
    case PLUTOVG_OPERATOR_HARD_LIGHT:
        return s * bm_inv(da) + d * bm_inv(sa) + (2.f * s <= sa ? 2.f * s * d : sa * da - 2.f * (da - d) * (sa - s));
    case PLUTOVG_OPERATOR_OVERLAY:
        return s * bm_inv(da) + d * bm_inv(sa) + (2.f * d <= da ? 2.f * s * d : sa * da - 2.f * (da - d) * (sa - s));
    case PLUTOVG_OPERATOR_SOFT_LIGHT: {
        float m = da > 0.f ? d / da : 0.f;
        float s2 = 2.f * s;
        float m4 = 4.f * m;
        float dark_src = d * (sa + (s2 - sa) * (1.f - m));
        float dark_dst = (m4 * m4 + m4) * (m - 1.f) + 7.f * m;
        float lite_dst = sqrtf(m) - m;
        float lite_src = d * sa + da * (s2 - sa) * (4.f * d <= da ? dark_dst : lite_dst);
        return s * bm_inv(da) + d * bm_inv(sa) + (s2 <= sa ? dark_src : lite_src);
    }
    default: return s + d * bm_inv(sa);
    }
}

static inline float bm_lum(float r, float g, float b) { return r * 0.30f + g * 0.59f + b * 0.11f; }
static inline float bm_sat(float r, float g, float b) { return fmaxf(r, fmaxf(g, b)) - fminf(r, fminf(g, b)); }

static inline void bm_set_sat(float* r, float* g, float* b, float s)
{
    float mn = fminf(*r, fminf(*g, *b));
    float mx = fmaxf(*r, fmaxf(*g, *b));
    float sat = mx - mn;
    *r = sat == 0.f ? 0.f : (*r - mn) * s / sat;
    *g = sat == 0.f ? 0.f : (*g - mn) * s / sat;
    *b = sat == 0.f ? 0.f : (*b - mn) * s / sat;
}

static inline void bm_set_lum(float* r, float* g, float* b, float l)
{
    float diff = l - bm_lum(*r, *g, *b);
    *r += diff;
    *g += diff;
    *b += diff;
}

static inline float bm_clip(float c, float mn, float mx, float l, float a)
{
    if(!(mx >= 0.f)) c = l + (c - l) * l / (l - mn);
    if(mx > a) c = l + (c - l) * (a - l) / (mx - l);
    return fmaxf(c, 0.f);
}

static inline void bm_clip_color(float* r, float* g, float* b, float a)
{
    float mn = fminf(*r, fminf(*g, *b));
    float mx = fmaxf(*r, fmaxf(*g, *b));
    float l = bm_lum(*r, *g, *b);
    *r = bm_clip(*r, mn, mx, l, a);
    *g = bm_clip(*g, mn, mx, l, a);
    *b = bm_clip(*b, mn, mx, l, a);
}

static inline uint32_t bm_pack(float r, float g, float b, float a)
{
    a = plutovg_clamp(a, 0.f, 1.f);
    r = plutovg_clamp(r, 0.f, a);
    g = plutovg_clamp(g, 0.f, a);
    b = plutovg_clamp(b, 0.f, a);
    return ((uint32_t)(a * 255.f + 0.5f) << 24) | ((uint32_t)(r * 255.f + 0.5f) << 16) | ((uint32_t)(g * 255.f + 0.5f) << 8) | (uint32_t)(b * 255.f + 0.5f);
}

static uint32_t bm_blend_pixel(int op, uint32_t src, uint32_t dst)
{
    if(op == PLUTOVG_OPERATOR_PLUS) {
        uint32_t a = plutovg_min(plutovg_alpha(src) + plutovg_alpha(dst), 255);
        uint32_t r = plutovg_min(plutovg_red(src) + plutovg_red(dst), 255);
        uint32_t g = plutovg_min(plutovg_green(src) + plutovg_green(dst), 255);
        uint32_t b = plutovg_min(plutovg_blue(src) + plutovg_blue(dst), 255);
        return (a << 24) | (r << 16) | (g << 8) | b;
    }

    if(src == 0) return dst;
    const float k = 1.f / 255.f;
    float r = plutovg_red(src) * k, g = plutovg_green(src) * k, b = plutovg_blue(src) * k, a = plutovg_alpha(src) * k;
    float dr = plutovg_red(dst) * k, dg = plutovg_green(dst) * k, db = plutovg_blue(dst) * k, da = plutovg_alpha(dst) * k;
    if(op < PLUTOVG_OPERATOR_HUE) {
        return bm_pack(bm_separable(op, r, dr, a, da), bm_separable(op, g, dg, a, da), bm_separable(op, b, db, a, da), da * bm_inv(a) + a);
    }

    float rr, gg, bb;
    switch(op) {
    case PLUTOVG_OPERATOR_HUE:
        rr = r * a; gg = g * a; bb = b * a;
        bm_set_sat(&rr, &gg, &bb, bm_sat(dr, dg, db) * a);
        bm_set_lum(&rr, &gg, &bb, bm_lum(dr, dg, db) * a);
        break;
    case PLUTOVG_OPERATOR_SATURATION:
        rr = dr * a; gg = dg * a; bb = db * a;
        bm_set_sat(&rr, &gg, &bb, bm_sat(r, g, b) * da);
        bm_set_lum(&rr, &gg, &bb, bm_lum(dr, dg, db) * a);
        break;
    case PLUTOVG_OPERATOR_COLOR:
        rr = r * da; gg = g * da; bb = b * da;
        bm_set_lum(&rr, &gg, &bb, bm_lum(dr, dg, db) * a);
        break;
    default:
        rr = dr * a; gg = dg * a; bb = db * a;
        bm_set_lum(&rr, &gg, &bb, bm_lum(r, g, b) * da);
        break;
    }

    bm_clip_color(&rr, &gg, &bb, a * da);
    return bm_pack(r * bm_inv(da) + dr * bm_inv(a) + rr, g * bm_inv(da) + dg * bm_inv(a) + gg, b * bm_inv(da) + db * bm_inv(a) + bb, a + da - a * da);
}

static inline void composition_blend_mode(int op, uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    for(int i = 0; i < length; i++) {
        uint32_t s = const_alpha == 255 ? src[i] : BYTE_MUL(src[i], const_alpha);
        dest[i] = bm_blend_pixel(op, s, dest[i]);
    }
}

static inline void composition_solid_blend_mode(int op, uint32_t* dest, int length, uint32_t color, uint32_t const_alpha)
{
    uint32_t s = const_alpha == 255 ? color : BYTE_MUL(color, const_alpha);
    for(int i = 0; i < length; i++) {
        dest[i] = bm_blend_pixel(op, s, dest[i]);
    }
}

#define BLEND_MODE_FUNCTIONS(name, op) \
    static void composition_##name(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha) { composition_blend_mode(op, dest, length, src, const_alpha); } \
    static void composition_solid_##name(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha) { composition_solid_blend_mode(op, dest, length, color, const_alpha); }

BLEND_MODE_FUNCTIONS(plus, PLUTOVG_OPERATOR_PLUS)
BLEND_MODE_FUNCTIONS(multiply, PLUTOVG_OPERATOR_MULTIPLY)
BLEND_MODE_FUNCTIONS(screen, PLUTOVG_OPERATOR_SCREEN)
BLEND_MODE_FUNCTIONS(overlay, PLUTOVG_OPERATOR_OVERLAY)
BLEND_MODE_FUNCTIONS(darken, PLUTOVG_OPERATOR_DARKEN)
BLEND_MODE_FUNCTIONS(lighten, PLUTOVG_OPERATOR_LIGHTEN)
BLEND_MODE_FUNCTIONS(color_dodge, PLUTOVG_OPERATOR_COLOR_DODGE)
BLEND_MODE_FUNCTIONS(color_burn, PLUTOVG_OPERATOR_COLOR_BURN)
BLEND_MODE_FUNCTIONS(hard_light, PLUTOVG_OPERATOR_HARD_LIGHT)
BLEND_MODE_FUNCTIONS(soft_light, PLUTOVG_OPERATOR_SOFT_LIGHT)
BLEND_MODE_FUNCTIONS(difference, PLUTOVG_OPERATOR_DIFFERENCE)
BLEND_MODE_FUNCTIONS(exclusion, PLUTOVG_OPERATOR_EXCLUSION)
BLEND_MODE_FUNCTIONS(hue, PLUTOVG_OPERATOR_HUE)
BLEND_MODE_FUNCTIONS(saturation, PLUTOVG_OPERATOR_SATURATION)
BLEND_MODE_FUNCTIONS(color, PLUTOVG_OPERATOR_COLOR)
BLEND_MODE_FUNCTIONS(luminosity, PLUTOVG_OPERATOR_LUMINOSITY)

#define BLEND_MODE_TABLE(prefix) \
    prefix##plus, prefix##multiply, prefix##screen, prefix##overlay, prefix##darken, prefix##lighten, \
    prefix##color_dodge, prefix##color_burn, prefix##hard_light, prefix##soft_light, prefix##difference, \
    prefix##exclusion, prefix##hue, prefix##saturation, prefix##color, prefix##luminosity

typedef void(*composition_solid_function_t)(uint32_t* dest, int length, uint32_t color, uint32_t const_alpha);

static const composition_solid_function_t composition_solid_table[] = {
    composition_solid_clear,
    composition_solid_source,
    composition_solid_destination,
    composition_solid_source_over,
    composition_solid_destination_over,
    composition_solid_source_in,
    composition_solid_destination_in,
    composition_solid_source_out,
    composition_solid_destination_out,
    composition_solid_source_atop,
    composition_solid_destination_atop,
    composition_solid_xor,
    BLEND_MODE_TABLE(composition_solid_)
};

static void composition_clear(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        plutovg_memfill32(dest, length, 0);
    } else {
        uint32_t ialpha = 255 - const_alpha;
        for(int i = 0; i < length; i++) {
            dest[i] = BYTE_MUL(dest[i], ialpha);
        }
    }
}

static void composition_source(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        memcpy(dest, src, length * sizeof(uint32_t));
    } else {
        uint32_t ialpha = 255 - const_alpha;
        for(int i = 0; i < length; i++) {
            dest[i] = INTERPOLATE_PIXEL_255(src[i], const_alpha, dest[i], ialpha);
        }
    }
}

static void composition_destination(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
}

static void composition_source_over(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    int i = 0;
    if(const_alpha == 255) {
        for(; i + 8 <= length; i += 8)
            pvg_source_over8(dest + i, pvg_load8(src + i));
        for(; i < length; i++) {
            uint32_t s = src[i];
            if(s >= 0xff000000) {
                dest[i] = s;
            } else if(s != 0) {
                dest[i] = s + BYTE_MUL(dest[i], plutovg_alpha(~s));
            }
        }
    } else {
        pvg_u16x32 ca = (pvg_u16x32){} + (uint16_t)const_alpha;
        for(; i + 8 <= length; i += 8)
            pvg_source_over8(dest + i, pvg_byte_mul8(pvg_load8(src + i), ca));
        for(; i < length; i++) {
            uint32_t s = BYTE_MUL(src[i], const_alpha);
            dest[i] = s + BYTE_MUL(dest[i], plutovg_alpha(~s));
        }
    }
}

static void composition_destination_over(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        for(int i = 0; i < length; i++) {
            uint32_t d = dest[i];
            dest[i] = d + BYTE_MUL(src[i], plutovg_alpha(~d));
        }
    } else {
        for(int i = 0; i < length; i++) {
            uint32_t d = dest[i];
            uint32_t s = BYTE_MUL(src[i], const_alpha);
            dest[i] = d + BYTE_MUL(s, plutovg_alpha(~d));
        }
    }
}

static void composition_source_in(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        for(int i = 0; i < length; i++) {
            dest[i] = BYTE_MUL(src[i], plutovg_alpha(dest[i]));
        }
    } else {
        uint32_t cia = 255 - const_alpha;
        for(int i = 0; i < length; i++) {
            uint32_t d = dest[i];
            uint32_t s = BYTE_MUL(src[i], const_alpha);
            dest[i] = INTERPOLATE_PIXEL_255(s, plutovg_alpha(d), d, cia);
        }
    }
}

static void composition_destination_in(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        for(int i = 0; i < length; i++) {
            dest[i] = BYTE_MUL(dest[i], plutovg_alpha(src[i]));
        }
    } else {
        uint32_t cia = 255 - const_alpha;
        for(int i = 0; i < length; i++) {
            uint32_t a = BYTE_MUL(plutovg_alpha(src[i]), const_alpha) + cia;
            dest[i] = BYTE_MUL(dest[i], a);
        }
    }
}

static void composition_source_out(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        for(int i = 0; i < length; i++) {
            dest[i] = BYTE_MUL(src[i], plutovg_alpha(~dest[i]));
        }
    } else {
        uint32_t cia = 255 - const_alpha;
        for(int i = 0; i < length; i++) {
            uint32_t s = BYTE_MUL(src[i], const_alpha);
            uint32_t d = dest[i];
            dest[i] = INTERPOLATE_PIXEL_255(s, plutovg_alpha(~d), d, cia);
        }
    }
}

static void composition_destination_out(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        for(int i = 0; i < length; i++) {
            dest[i] = BYTE_MUL(dest[i], plutovg_alpha(~src[i]));
        }
    } else {
        uint32_t cia = 255 - const_alpha;
        for(int i = 0; i < length; i++) {
            uint32_t sia = BYTE_MUL(plutovg_alpha(~src[i]), const_alpha) + cia;
            dest[i] = BYTE_MUL(dest[i], sia);
        }
    }
}

static void composition_source_atop(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        for(int i = 0; i < length; i++) {
            uint32_t s = src[i];
            uint32_t d = dest[i];
            dest[i] = INTERPOLATE_PIXEL_255(s, plutovg_alpha(d), d, plutovg_alpha(~s));
        }
    } else {
        for(int i = 0; i < length; i++) {
            uint32_t s = BYTE_MUL(src[i], const_alpha);
            uint32_t d = dest[i];
            dest[i] = INTERPOLATE_PIXEL_255(s, plutovg_alpha(d), d, plutovg_alpha(~s));
        }
    }
}

static void composition_destination_atop(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        for(int i = 0; i < length; i++) {
            uint32_t s = src[i];
            uint32_t d = dest[i];
            dest[i] = INTERPOLATE_PIXEL_255(d, plutovg_alpha(s), s, plutovg_alpha(~d));
        }
    } else {
        uint32_t cia = 255 - const_alpha;
        for(int i = 0; i < length; i++) {
            uint32_t s = BYTE_MUL(src[i], const_alpha);
            uint32_t d = dest[i];
            uint32_t a = plutovg_alpha(s) + cia;
            dest[i] = INTERPOLATE_PIXEL_255(d, a, s, plutovg_alpha(~d));
        }
    }
}

static void composition_xor(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha)
{
    if(const_alpha == 255) {
        for(int i = 0; i < length; i++) {
            uint32_t d = dest[i];
            uint32_t s = src[i];
            dest[i] = INTERPOLATE_PIXEL_255(s, plutovg_alpha(~d), d, plutovg_alpha(~s));
        }
    } else {
        for(int i = 0; i < length; i++) {
            uint32_t d = dest[i];
            uint32_t s = BYTE_MUL(src[i], const_alpha);
            dest[i] = INTERPOLATE_PIXEL_255(s, plutovg_alpha(~d), d, plutovg_alpha(~s));
        }
    }
}

typedef void(*composition_function_t)(uint32_t* dest, int length, const uint32_t* src, uint32_t const_alpha);

static const composition_function_t composition_table[] = {
    composition_clear,
    composition_source,
    composition_destination,
    composition_source_over,
    composition_destination_over,
    composition_source_in,
    composition_destination_in,
    composition_source_out,
    composition_destination_out,
    composition_source_atop,
    composition_destination_atop,
    composition_xor,
    BLEND_MODE_TABLE(composition_)
};

static void blend_solid(plutovg_surface_t* surface, plutovg_operator_t op, uint32_t solid, const plutovg_span_buffer_t* span_buffer)
{
    composition_solid_function_t func = composition_solid_table[op];
    int count = span_buffer->spans.size;
    const plutovg_span_t* spans = span_buffer->spans.data;
    while(count--) {
        uint32_t* target = (uint32_t*)(surface->data + spans->y * surface->stride) + spans->x;
        func(target, spans->len, solid, spans->coverage);
        ++spans;
    }
}

#define BUFFER_SIZE 1024
static void blend_linear_gradient(plutovg_surface_t* surface, plutovg_operator_t op, const gradient_data_t* gradient, const plutovg_span_buffer_t* span_buffer)
{
    composition_function_t func = composition_table[op];
    unsigned int buffer[BUFFER_SIZE];

    linear_gradient_values_t v;
    v.dx = gradient->values.linear.x2 - gradient->values.linear.x1;
    v.dy = gradient->values.linear.y2 - gradient->values.linear.y1;
    v.l = v.dx * v.dx + v.dy * v.dy;
    v.off = 0.f;
    if(v.l != 0.f) {
        v.dx /= v.l;
        v.dy /= v.l;
        v.off = -v.dx * gradient->values.linear.x1 - v.dy * gradient->values.linear.y1;
    }

    int count = span_buffer->spans.size;
    const plutovg_span_t* spans = span_buffer->spans.data;
    while(count--) {
        int length = spans->len;
        int x = spans->x;
        while(length) {
            int l = plutovg_min(length, BUFFER_SIZE);
            fetch_linear_gradient(buffer, &v, gradient, spans->y, x, l);
            uint32_t* target = (uint32_t*)(surface->data + spans->y * surface->stride) + x;
            func(target, l, buffer, spans->coverage);
            x += l;
            length -= l;
        }

        ++spans;
    }
}

static void blend_radial_gradient(plutovg_surface_t* surface, plutovg_operator_t op, const gradient_data_t* gradient, const plutovg_span_buffer_t* span_buffer)
{
    composition_function_t func = composition_table[op];
    unsigned int buffer[BUFFER_SIZE];

    radial_gradient_values_t v;
    v.dx = gradient->values.radial.cx - gradient->values.radial.fx;
    v.dy = gradient->values.radial.cy - gradient->values.radial.fy;
    v.dr = gradient->values.radial.cr - gradient->values.radial.fr;
    v.sqrfr = gradient->values.radial.fr * gradient->values.radial.fr;
    v.a = v.dr * v.dr - v.dx * v.dx - v.dy * v.dy;
    v.extended = gradient->values.radial.fr != 0.f || v.a <= 0.f;

    int count = span_buffer->spans.size;
    const plutovg_span_t* spans = span_buffer->spans.data;
    while(count--) {
        int length = spans->len;
        int x = spans->x;
        while(length) {
            int l = plutovg_min(length, BUFFER_SIZE);
            fetch_radial_gradient(buffer, &v, gradient, spans->y, x, l);
            uint32_t* target = (uint32_t*)(surface->data + spans->y * surface->stride) + x;
            func(target, l, buffer, spans->coverage);
            x += l;
            length -= l;
        }

        ++spans;
    }
}

static void blend_untransformed_argb(plutovg_surface_t* surface, plutovg_operator_t op, const texture_data_t* texture, const plutovg_span_buffer_t* span_buffer)
{
    composition_function_t func = composition_table[op];

    const int image_width = texture->width;
    const int image_height = texture->height;

    int xoff = (int)(texture->matrix.e);
    int yoff = (int)(texture->matrix.f);

    int count = span_buffer->spans.size;
    const plutovg_span_t* spans = span_buffer->spans.data;
    while(count--) {
        int x = spans->x;
        int length = spans->len;
        int sx = xoff + x;
        int sy = yoff + spans->y;
        if(sy >= 0 && sy < image_height && sx < image_width) {
            if(sx < 0) {
                x -= sx;
                length += sx;
                sx = 0;
            }

            if(sx + length > image_width)
                length = image_width - sx;
            if(length > 0) {
                const int coverage = (spans->coverage * texture->const_alpha) >> 8;
                const uint32_t* src = (const uint32_t*)(texture->data + sy * texture->stride) + sx;
                uint32_t* dest = (uint32_t*)(surface->data + spans->y * surface->stride) + x;
                func(dest, length, src, coverage);
            }
        }

        ++spans;
    }
}

#define FIXED_SCALE (1 << 16)
static void blend_transformed_argb(plutovg_surface_t* surface, plutovg_operator_t op, const texture_data_t* texture, const plutovg_span_buffer_t* span_buffer)
{
    composition_function_t func = composition_table[op];
    uint32_t buffer[BUFFER_SIZE];

    int image_width = texture->width;
    int image_height = texture->height;

    int fdx = (int)(texture->matrix.a * FIXED_SCALE);
    int fdy = (int)(texture->matrix.b * FIXED_SCALE);

    int count = span_buffer->spans.size;
    const plutovg_span_t* spans = span_buffer->spans.data;
    while(count--) {
        uint32_t* target = (uint32_t*)(surface->data + spans->y * surface->stride) + spans->x;

        const float cx = spans->x + 0.5f;
        const float cy = spans->y + 0.5f;

        int x = (int)((texture->matrix.c * cy + texture->matrix.a * cx + texture->matrix.e) * FIXED_SCALE);
        int y = (int)((texture->matrix.d * cy + texture->matrix.b * cx + texture->matrix.f) * FIXED_SCALE);

        int length = spans->len;
        const int coverage = (spans->coverage * texture->const_alpha) >> 8;
        while(length) {
            int l = plutovg_min(length, BUFFER_SIZE);
            const uint32_t* end = buffer + l;
            uint32_t* b = buffer;
            while(b < end) {
                int px = x >> 16;
                int py = y >> 16;
                if((px < 0) || (px >= image_width) || (py < 0) || (py >= image_height)) {
                    *b = 0x00000000;
                } else {
                    *b = ((const uint32_t*)(texture->data + py * texture->stride))[px];
                }

                x += fdx;
                y += fdy;
                ++b;
            }

            func(target, l, buffer, coverage);
            target += l;
            length -= l;
        }

        ++spans;
    }
}

// napi-zig-image: tiny-skia's highp `bilinear` / `bicubic` stages with
// `SpreadMode::Pad` (coordinates clamped to the image), then `clamp_0` and
// `clamp_a` for bicubic, stored as 8-bit premultiplied ARGB.
static inline float filtered_bicubic_near(float t)
{
    return t * (t * ((-21.f / 18.f) * t + 27.f / 18.f) + 9.f / 18.f) + 1.f / 18.f;
}

static inline float filtered_bicubic_far(float t)
{
    return (t * t) * ((7.f / 18.f) * t - 6.f / 18.f);
}

static inline uint32_t filtered_sample(const texture_data_t* texture, float x, float y)
{
    // Exclusive -> inclusive, as tiny-skia's `gather_ix`.
    float w = texture->max_x;
    float h = texture->max_y;
    x = x > 0.f ? (x < w ? x : w) : 0.f;
    y = y > 0.f ? (y < h ? y : h) : 0.f;
    return ((const uint32_t*)(texture->data + (int)y * texture->stride))[(int)x];
}

static uint32_t filtered_pixel(const texture_data_t* texture, float x, float y, bool bicubic)
{
    float fx = (x + 0.5f) - floorf(x + 0.5f);
    float fy = (y + 0.5f) - floorf(y + 0.5f);
    float wx[4], wy[4];
    int n;
    float start;
    if(bicubic) {
        wx[0] = filtered_bicubic_far(1.f - fx);
        wx[1] = filtered_bicubic_near(1.f - fx);
        wx[2] = filtered_bicubic_near(fx);
        wx[3] = filtered_bicubic_far(fx);
        wy[0] = filtered_bicubic_far(1.f - fy);
        wy[1] = filtered_bicubic_near(1.f - fy);
        wy[2] = filtered_bicubic_near(fy);
        wy[3] = filtered_bicubic_far(fy);
        n = 4;
        start = -1.5f;
    } else {
        wx[0] = 1.f - fx;
        wx[1] = fx;
        wy[0] = 1.f - fy;
        wy[1] = fy;
        n = 2;
        start = -0.5f;
    }

    float r = 0.f, g = 0.f, b = 0.f, a = 0.f;
    float sy = y + start;
    for(int j = 0; j < n; j++) {
        float sx = x + start;
        for(int i = 0; i < n; i++) {
            uint32_t p = filtered_sample(texture, sx, sy);
            float weight = wx[i] * wy[j];
            r += weight * (float)((p >> 16) & 0xff);
            g += weight * (float)((p >> 8) & 0xff);
            b += weight * (float)(p & 0xff);
            a += weight * (float)(p >> 24);
            sx += 1.f;
        }

        sy += 1.f;
    }

    // clamp_0 and clamp_a: [0, 1], in 0..255 here.
    r = plutovg_clamp(r, 0.f, 255.f);
    g = plutovg_clamp(g, 0.f, 255.f);
    b = plutovg_clamp(b, 0.f, 255.f);
    a = plutovg_clamp(a, 0.f, 255.f);
    uint32_t ia = (uint32_t)(a + 0.5f);
    uint32_t ir = (uint32_t)(r + 0.5f);
    uint32_t ig = (uint32_t)(g + 0.5f);
    uint32_t ib = (uint32_t)(b + 0.5f);
    // Keep the result premultiplied.
    if(ir > ia) ir = ia;
    if(ig > ia) ig = ia;
    if(ib > ia) ib = ia;
    return (ia << 24) | (ir << 16) | (ig << 8) | ib;
}

static void blend_transformed_filtered_argb(plutovg_surface_t* surface, plutovg_operator_t op, const texture_data_t* texture, const plutovg_span_buffer_t* span_buffer, bool bicubic)
{
    composition_function_t func = composition_table[op];
    uint32_t buffer[BUFFER_SIZE];

    int count = span_buffer->spans.size;
    const plutovg_span_t* spans = span_buffer->spans.data;
    while(count--) {
        uint32_t* target = (uint32_t*)(surface->data + spans->y * surface->stride) + spans->x;
        const float cy = spans->y + 0.5f;
        int px = spans->x;
        int length = spans->len;
        const int coverage = (spans->coverage * texture->const_alpha) >> 8;
        while(length) {
            int l = plutovg_min(length, BUFFER_SIZE);
            for(int i = 0; i < l; i++) {
                const float cx = px + i + 0.5f;
                float x = texture->matrix.a * cx + texture->matrix.c * cy + texture->matrix.e;
                float y = texture->matrix.b * cx + texture->matrix.d * cy + texture->matrix.f;
                buffer[i] = filtered_pixel(texture, x, y, bicubic);
            }

            func(target, l, buffer, coverage);
            target += l;
            px += l;
            length -= l;
        }

        ++spans;
    }
}

static void blend_untransformed_tiled_argb(plutovg_surface_t* surface, plutovg_operator_t op, const texture_data_t* texture, const plutovg_span_buffer_t* span_buffer)
{
    composition_function_t func = composition_table[op];

    int image_width = texture->width;
    int image_height = texture->height;

    int xoff = (int)(texture->matrix.e) % image_width;
    int yoff = (int)(texture->matrix.f) % image_height;

    if(xoff < 0)
        xoff += image_width;
    if(yoff < 0) {
        yoff += image_height;
    }

    int count = span_buffer->spans.size;
    const plutovg_span_t* spans = span_buffer->spans.data;
    while(count--) {
        int x = spans->x;
        int length = spans->len;
        int sx = (xoff + spans->x) % image_width;
        int sy = (spans->y + yoff) % image_height;
        if(sx < 0)
            sx += image_width;
        if(sy < 0) {
            sy += image_height;
        }

        const int coverage = (spans->coverage * texture->const_alpha) >> 8;
        while(length) {
            int l = plutovg_min(image_width - sx, length);
            if(BUFFER_SIZE < l)
                l = BUFFER_SIZE;
            const uint32_t* src = (const uint32_t*)(texture->data + sy * texture->stride) + sx;
            uint32_t* dest = (uint32_t*)(surface->data + spans->y * surface->stride) + x;
            func(dest, l, src, coverage);
            x += l;
            sx += l;
            length -= l;
            if(sx >= image_width) {
                sx = 0;
            }
        }

        ++spans;
    }
}

static void blend_transformed_tiled_argb(plutovg_surface_t* surface, plutovg_operator_t op, const texture_data_t* texture, const plutovg_span_buffer_t* span_buffer)
{
    composition_function_t func = composition_table[op];
    uint32_t buffer[BUFFER_SIZE];

    int image_width = texture->width;
    int image_height = texture->height;
    const int scanline_offset = texture->stride / 4;

    int fdx = (int)(texture->matrix.a * FIXED_SCALE);
    int fdy = (int)(texture->matrix.b * FIXED_SCALE);

    int count = span_buffer->spans.size;
    const plutovg_span_t* spans = span_buffer->spans.data;
    while(count--) {
        uint32_t* target = (uint32_t*)(surface->data + spans->y * surface->stride) + spans->x;
        const uint32_t* image_bits = (const uint32_t*)texture->data;

        const float cx = spans->x + 0.5f;
        const float cy = spans->y + 0.5f;

        int x = (int)((texture->matrix.c * cy + texture->matrix.a * cx + texture->matrix.e) * FIXED_SCALE);
        int y = (int)((texture->matrix.d * cy + texture->matrix.b * cx + texture->matrix.f) * FIXED_SCALE);

        const int coverage = (spans->coverage * texture->const_alpha) >> 8;
        int length = spans->len;
        while(length) {
            int l = plutovg_min(length, BUFFER_SIZE);
            const uint32_t* end = buffer + l;
            uint32_t* b = buffer;
            while(b < end) {
                int px = x >> 16;
                int py = y >> 16;
                px %= image_width;
                py %= image_height;
                if(px < 0) px += image_width;
                if(py < 0) py += image_height;
                int y_offset = py * scanline_offset;

                assert(px >= 0 && px < image_width);
                assert(py >= 0 && py < image_height);

                *b = image_bits[y_offset + px];
                x += fdx;
                y += fdy;
                ++b;
            }

            func(target, l, buffer, coverage);
            target += l;
            length -= l;
        }

        ++spans;
    }
}

static inline uint32_t interpolate_4_pixels(uint32_t tl, uint32_t tr, uint32_t bl, uint32_t br, uint32_t distx, uint32_t disty)
{
    uint32_t idistx = 256 - distx;
    uint32_t idisty = 256 - disty;
    uint32_t xtop = INTERPOLATE_PIXEL_256(tl, idistx, tr, distx);
    uint32_t xbot = INTERPOLATE_PIXEL_256(bl, idistx, br, distx);
    return INTERPOLATE_PIXEL_256(xtop, idisty, xbot, disty);
}

#define HALF_POINT (1 << 15)
static void blend_transformed_bilinear_tiled_argb(plutovg_surface_t* surface, plutovg_operator_t op, const texture_data_t* texture, const plutovg_span_buffer_t* span_buffer)
{
    composition_function_t func = composition_table[op];
    uint32_t buffer[BUFFER_SIZE];

    int image_width = texture->width;
    int image_height = texture->height;

    int fdx = (int)(texture->matrix.a * FIXED_SCALE);
    int fdy = (int)(texture->matrix.b * FIXED_SCALE);

    int count = span_buffer->spans.size;
    const plutovg_span_t* spans = span_buffer->spans.data;
    while(count--) {
        uint32_t* target = (uint32_t*)(surface->data + spans->y * surface->stride) + spans->x;

        const float cx = spans->x + 0.5f;
        const float cy = spans->y + 0.5f;

        int fx = (int)((texture->matrix.c * cy + texture->matrix.a * cx + texture->matrix.e) * FIXED_SCALE);
        int fy = (int)((texture->matrix.d * cy + texture->matrix.b * cx + texture->matrix.f) * FIXED_SCALE);

        fx -= HALF_POINT;
        fy -= HALF_POINT;

        const int coverage = (spans->coverage * texture->const_alpha) >> 8;
        int length = spans->len;
        while(length) {
            int l = plutovg_min(length, BUFFER_SIZE);
            const uint32_t* end = buffer + l;
            uint32_t* b = buffer;
            while (b < end) {
                int x1 = (fx >> 16) % image_width;
                int y1 = (fy >> 16) % image_height;

                if(x1 < 0) x1 += image_width;
                if(y1 < 0) y1 += image_height;

                int x2 = (x1 + 1) % image_width;
                int y2 = (y1 + 1) % image_height;

                const uint32_t* s1 = (const uint32_t*)(texture->data + y1 * texture->stride);
                const uint32_t* s2 = (const uint32_t*)(texture->data + y2 * texture->stride);

                uint32_t tl = s1[x1];
                uint32_t tr = s1[x2];
                uint32_t bl = s2[x1];
                uint32_t br = s2[x2];

                int distx = (fx & 0x0000ffff) >> 8;
                int disty = (fy & 0x0000ffff) >> 8;
                *b = interpolate_4_pixels(tl, tr, bl, br, distx, disty);

                fx += fdx;
                fy += fdy;
                ++b;
            }

            func(target, l, buffer, coverage);
            target += l;
            length -= l;
        }

        ++spans;
    }
}

static void plutovg_blend_color(plutovg_canvas_t* canvas, const plutovg_color_t* color, const plutovg_span_buffer_t* span_buffer)
{
    plutovg_state_t* state = canvas->state;
    uint32_t solid = premultiply_color_with_opacity(color, state->opacity);
    uint32_t alpha = plutovg_alpha(solid);

    if(alpha == 255 && state->op == PLUTOVG_OPERATOR_SRC_OVER) {
        blend_solid(canvas->surface, PLUTOVG_OPERATOR_SRC, solid, span_buffer);
    } else {
        blend_solid(canvas->surface, state->op, solid, span_buffer);
    }
}

static void plutovg_blend_gradient(plutovg_canvas_t* canvas, const plutovg_gradient_paint_t* gradient, const plutovg_span_buffer_t* span_buffer)
{
    if(gradient->nstops == 0)
        return;
    plutovg_state_t* state = canvas->state;
    gradient_data_t data;
    data.spread = gradient->spread;
    data.matrix = gradient->matrix;
    plutovg_matrix_multiply(&data.matrix, &data.matrix, &state->matrix);
    if(!plutovg_matrix_invert(&data.matrix, &data.matrix))
        return;
    int i, pos = 0, nstops = gradient->nstops;
    const plutovg_gradient_stop_t *curr, *next, *start, *last;
    uint32_t curr_color, next_color, last_color;
    uint32_t dist, idist;
    float delta, t, incr, fpos;
    float opacity = state->opacity;

    start = gradient->stops;
    curr = start;
    curr_color = premultiply_color_with_opacity(&curr->color, opacity);

    data.colortable[pos++] = curr_color;
    incr = 1.0f / COLOR_TABLE_SIZE;
    fpos = 1.5f * incr;

    while(fpos <= curr->offset) {
        data.colortable[pos] = data.colortable[pos - 1];
        ++pos;
        fpos += incr;
    }

    for(i = 0; i < nstops - 1; i++) {
        curr = (start + i);
        next = (start + i + 1);
        if(curr->offset == next->offset)
            continue;
        delta = 1.f / (next->offset - curr->offset);
        next_color = premultiply_color_with_opacity(&next->color, opacity);
        while(fpos < next->offset && pos < COLOR_TABLE_SIZE) {
            t = (fpos - curr->offset) * delta;
            /* napi-zig-image: interpolate straight (non-premultiplied)
               colors, as SVG and resvg do, then premultiply. */
            plutovg_color_t c;
            c.r = curr->color.r + (next->color.r - curr->color.r) * t;
            c.g = curr->color.g + (next->color.g - curr->color.g) * t;
            c.b = curr->color.b + (next->color.b - curr->color.b) * t;
            c.a = curr->color.a + (next->color.a - curr->color.a) * t;
            data.colortable[pos] = premultiply_color_with_opacity(&c, opacity);
            ++pos;
            fpos += incr;
        }

        curr_color = next_color;
    }

    last = start + nstops - 1;
    last_color = premultiply_color_with_opacity(&last->color, opacity);
    for(; pos < COLOR_TABLE_SIZE; ++pos) {
        data.colortable[pos] = last_color;
    }

    if(gradient->type == PLUTOVG_GRADIENT_TYPE_LINEAR) {
        data.values.linear.x1 = gradient->values[0];
        data.values.linear.y1 = gradient->values[1];
        data.values.linear.x2 = gradient->values[2];
        data.values.linear.y2 = gradient->values[3];
        blend_linear_gradient(canvas->surface, state->op, &data, span_buffer);
    } else {
        data.values.radial.cx = gradient->values[0];
        data.values.radial.cy = gradient->values[1];
        data.values.radial.cr = gradient->values[2];
        data.values.radial.fx = gradient->values[3];
        data.values.radial.fy = gradient->values[4];
        data.values.radial.fr = gradient->values[5];
        blend_radial_gradient(canvas->surface, state->op, &data, span_buffer);
    }
}

static void plutovg_blend_texture(plutovg_canvas_t* canvas, const plutovg_texture_paint_t* texture, const plutovg_span_buffer_t* span_buffer)
{
    if(texture->surface == NULL)
        return;
    plutovg_state_t* state = canvas->state;
    texture_data_t data;
    data.matrix = texture->matrix;
    data.data = texture->surface->data;
    data.width = texture->surface->width;
    data.height = texture->surface->height;
    data.stride = texture->surface->stride;
    data.const_alpha = lroundf(state->opacity * texture->opacity * 256);
    /* (once per paint: filtered_sample's clamp, per tap, was most of the time) */
    data.max_x = nextafterf((float)data.width, 0.f);
    data.max_y = nextafterf((float)data.height, 0.f);

    plutovg_matrix_multiply(&data.matrix, &data.matrix, &state->matrix);
    if(!plutovg_matrix_invert(&data.matrix, &data.matrix))
        return;
    const plutovg_matrix_t* matrix = &data.matrix;
    if(texture->type == PLUTOVG_TEXTURE_TYPE_PLAIN_BILINEAR || texture->type == PLUTOVG_TEXTURE_TYPE_PLAIN_BICUBIC) {
        // As tiny-skia: a translation samples the nearest pixel.
        if(!(matrix->a == 1 && matrix->b == 0 && matrix->c == 0 && matrix->d == 1)) {
            blend_transformed_filtered_argb(canvas->surface, state->op, &data, span_buffer, texture->type == PLUTOVG_TEXTURE_TYPE_PLAIN_BICUBIC);
        } else {
            blend_transformed_argb(canvas->surface, state->op, &data, span_buffer);
        }

        return;
    }

    if(matrix->a == 1 && matrix->b == 0 && matrix->c == 0 && matrix->d == 1) {
        if(texture->type == PLUTOVG_TEXTURE_TYPE_PLAIN) {
            blend_untransformed_argb(canvas->surface, state->op, &data, span_buffer);
        } else {
            blend_untransformed_tiled_argb(canvas->surface, state->op, &data, span_buffer);
        }
    } else {
        if(texture->type == PLUTOVG_TEXTURE_TYPE_PLAIN) {
            blend_transformed_argb(canvas->surface, state->op, &data, span_buffer);
        } else if(fabsf(matrix->b) > 1e-6f || fabsf(matrix->c) > 1e-6f) {
            blend_transformed_bilinear_tiled_argb(canvas->surface, state->op, &data, span_buffer);
        } else {
            blend_transformed_tiled_argb(canvas->surface, state->op, &data, span_buffer);
        }
    }
}

void plutovg_blend(plutovg_canvas_t* canvas, const plutovg_span_buffer_t* span_buffer)
{
    if(span_buffer->spans.size == 0)
        return;
    if(canvas->state->paint == NULL) {
        plutovg_blend_color(canvas, &canvas->state->color, span_buffer);
        return;
    }

    plutovg_paint_t* paint = canvas->state->paint;
    if(paint->type == PLUTOVG_PAINT_TYPE_COLOR) {
        plutovg_solid_paint_t* solid = (plutovg_solid_paint_t*)(paint);
        plutovg_blend_color(canvas, &solid->color, span_buffer);
    } else if(paint->type == PLUTOVG_PAINT_TYPE_GRADIENT) {
        plutovg_gradient_paint_t* gradient = (plutovg_gradient_paint_t*)(paint);
        plutovg_blend_gradient(canvas, gradient, span_buffer);
    } else {
        plutovg_texture_paint_t* texture = (plutovg_texture_paint_t*)(paint);
        plutovg_blend_texture(canvas, texture, span_buffer);
    }
}
