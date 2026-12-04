// napi-zig-image: the filter primitives, ported from resvg 0.49
// (crates/resvg/src/filter). Images are plutovg's premultiplied ARGB32
// pixels; the rounding follows resvg's (which works on premultiplied RGBA8).

#include "svgfilterelement.h"
#include "svgrenderstate.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>

namespace lunasvg {

namespace {

inline uint32_t chA(uint32_t p) { return p >> 24; }
inline uint32_t chR(uint32_t p) { return (p >> 16) & 0xff; }
inline uint32_t chG(uint32_t p) { return (p >> 8) & 0xff; }
inline uint32_t chB(uint32_t p) { return p & 0xff; }
inline uint32_t pack(uint32_t r, uint32_t g, uint32_t b, uint32_t a) { return (a << 24) | (r << 16) | (g << 8) | b; }

// Rust's `f32 as u8`: truncation, saturating (NaN is 0).
inline uint32_t toU8(float v)
{
    if(!(v > 0.f))
        return 0;
    if(v >= 255.f)
        return 255;
    return static_cast<uint32_t>(v);
}

inline float bound(float min, float v, float max)
{
    if(v > max)
        return max;
    if(v >= min)
        return v;
    return min;
}

struct IntRect {
    int x = 0, y = 0, w = 0, h = 0;
    int right() const { return x + w; }
    int bottom() const { return y + h; }
    bool operator==(const IntRect& o) const { return x == o.x && y == o.y && w == o.w && h == o.h; }
    bool operator!=(const IntRect& o) const { return !(*this == o); }
};

struct Pixmap {
    int w = 0, h = 0;
    std::vector<uint32_t> px;
    Pixmap(int w, int h) : w(w), h(h), px(static_cast<size_t>(w) * h, 0) {}
};

using PixmapRef = std::shared_ptr<Pixmap>;

struct Image {
    PixmapRef pix;
    IntRect region;
    bool linear = false;
};

struct Result {
    std::string name;
    Image image;
};


const uint8_t kSrgbToLinear[256] = {
    0,   0,   0,   0,   0,   0,  0,    1,   1,   1,   1,   1,   1,   1,   1,   1,
    1,   1,   2,   2,   2,   2,  2,    2,   2,   2,   3,   3,   3,   3,   3,   3,
    4,   4,   4,   4,   4,   5,  5,    5,   5,   6,   6,   6,   6,   7,   7,   7,
    8,   8,   8,   8,   9,   9,  9,   10,  10,  10,  11,  11,  12,  12,  12,  13,
    13,  13,  14,  14,  15,  15,  16,  16,  17,  17,  17,  18,  18,  19,  19,  20,
    20,  21,  22,  22,  23,  23,  24,  24,  25,  25,  26,  27,  27,  28,  29,  29,
    30,  30,  31,  32,  32,  33,  34,  35,  35,  36,  37,  37,  38,  39,  40,  41,
    41,  42,  43,  44,  45,  45,  46,  47,  48,  49,  50,  51,  51,  52,  53,  54,
    55,  56,  57,  58,  59,  60,  61,  62,  63,  64,  65,  66,  67,  68,  69,  70,
    71,  72,  73,  74,  76,  77,  78,  79,  80,  81,  82,  84,  85,  86,  87,  88,
    90,  91,  92,  93,  95,  96,  97,  99, 100, 101, 103, 104, 105, 107, 108, 109,
    111, 112, 114, 115, 116, 118, 119, 121, 122, 124, 125, 127, 128, 130, 131, 133,
    134, 136, 138, 139, 141, 142, 144, 146, 147, 149, 151, 152, 154, 156, 157, 159,
    161, 163, 164, 166, 168, 170, 171, 173, 175, 177, 179, 181, 183, 184, 186, 188,
    190, 192, 194, 196, 198, 200, 202, 204, 206, 208, 210, 212, 214, 216, 218, 220,
    222, 224, 226, 229, 231, 233, 235, 237, 239, 242, 244, 246, 248, 250, 253, 255,
};

const uint8_t kLinearToSrgb[256] = {
    0,  13,  22,  28,  34,  38,  42,  46,  50,  53,  56,  59,  61,  64,  66,  69,
    71,  73,  75,  77,  79,  81,  83,  85,  86,  88,  90,  92,  93,  95,  96,  98,
    99, 101, 102, 104, 105, 106, 108, 109, 110, 112, 113, 114, 115, 117, 118, 119,
    120, 121, 122, 124, 125, 126, 127, 128, 129, 130, 131, 132, 133, 134, 135, 136,
    137, 138, 139, 140, 141, 142, 143, 144, 145, 146, 147, 148, 148, 149, 150, 151,
    152, 153, 154, 155, 155, 156, 157, 158, 159, 159, 160, 161, 162, 163, 163, 164,
    165, 166, 167, 167, 168, 169, 170, 170, 171, 172, 173, 173, 174, 175, 175, 176,
    177, 178, 178, 179, 180, 180, 181, 182, 182, 183, 184, 185, 185, 186, 187, 187,
    188, 189, 189, 190, 190, 191, 192, 192, 193, 194, 194, 195, 196, 196, 197, 197,
    198, 199, 199, 200, 200, 201, 202, 202, 203, 203, 204, 205, 205, 206, 206, 207,
    208, 208, 209, 209, 210, 210, 211, 212, 212, 213, 213, 214, 214, 215, 215, 216,
    216, 217, 218, 218, 219, 219, 220, 220, 221, 221, 222, 222, 223, 223, 224, 224,
    225, 226, 226, 227, 227, 228, 228, 229, 229, 230, 230, 231, 231, 232, 232, 233,
    233, 234, 234, 235, 235, 236, 236, 237, 237, 238, 238, 238, 239, 239, 240, 240,
    241, 241, 242, 242, 243, 243, 244, 244, 245, 245, 246, 246, 246, 247, 247, 248,
    248, 249, 249, 250, 250, 251, 251, 251, 252, 252, 253, 253, 254, 254, 255, 255,
};

void multiplyAlpha(Pixmap& pix)
{
    for(auto& p : pix.px) {
        float a = chA(p) / 255.f;
        p = pack(toU8(chR(p) * a + 0.5f), toU8(chG(p) * a + 0.5f), toU8(chB(p) * a + 0.5f), chA(p));
    }
}

void demultiplyAlpha(Pixmap& pix)
{
    for(auto& p : pix.px) {
        float a = chA(p) / 255.f;
        p = pack(toU8(chR(p) / a + 0.5f), toU8(chG(p) / a + 0.5f), toU8(chB(p) / a + 0.5f), chA(p));
    }
}

// demultiplyAlpha, the table and multiplyAlpha of one channel `c` of a
// pixel with alpha `a`: a function of (a, c), tabulated once per direction.
struct ColorSpaceLut {
    uint8_t v[256 * 256];
    explicit ColorSpaceLut(const uint8_t* table)
    {
        for(uint32_t a = 0; a < 256; a++) {
            float af = a / 255.f;
            for(uint32_t c = 0; c < 256; c++) {
                v[a * 256 + c] = static_cast<uint8_t>(toU8(table[toU8(c / af + 0.5f)] * af + 0.5f));
            }
        }
    }
};

void convertColorSpace(Pixmap& pix, bool toLinear)
{
    static const ColorSpaceLut toLinearLut(kSrgbToLinear);
    static const ColorSpaceLut toSrgbLut(kLinearToSrgb);
    const uint8_t* lut = toLinear ? toLinearLut.v : toSrgbLut.v;
    for(auto& p : pix.px) {
        const uint8_t* row = lut + chA(p) * 256;
        p = pack(row[chR(p)], row[chG(p)], row[chB(p)], chA(p));
    }
}

PixmapRef clonePixmap(const Pixmap& pix) { return std::make_shared<Pixmap>(pix); }

// A pixmap this image owns alone (resvg's `take`).
PixmapRef take(Image& image)
{
    if(image.pix.use_count() > 1)
        image.pix = clonePixmap(*image.pix);
    return image.pix;
}

Image intoColorSpace(Image image, bool linear)
{
    if(image.linear != linear) {
        auto pix = clonePixmap(*image.pix);
        convertColorSpace(*pix, linear);
        image.pix = pix;
        image.linear = linear;
    }

    return image;
}

Image fromPixmap(PixmapRef pix, bool linear)
{
    Image image;
    image.region = { 0, 0, pix->w, pix->h };
    image.pix = std::move(pix);
    image.linear = linear;
    return image;
}

typedef uint32_t U32x8 __attribute__((vector_size(32)));

// Draws `src` onto `dst` at (dx, dy) with a plutovg operator.
void draw(Pixmap& dst, const Pixmap& src, int dx, int dy, int op)
{
    if(op == PLUTOVG_OPERATOR_SRC_OVER) {
        int x0 = std::max(0, dx), y0 = std::max(0, dy);
        int x1 = std::min(dst.w, dx + src.w), y1 = std::min(dst.h, dy + src.h);
        for(int y = y0; y < y1; y++) {
            const uint32_t* s = &src.px[static_cast<size_t>(y - dy) * src.w + (x0 - dx)];
            uint32_t* d = &dst.px[static_cast<size_t>(y) * dst.w + x0];
            int x = x0;
            // Eight pixels at a time, the same arithmetic in 32-bit lanes (an
            // opaque source gives the source, a transparent one the
            // destination, as the branches below).
            for(; x + 8 <= x1; x += 8, s += 8, d += 8) {
                U32x8 sp, dp;
                std::memcpy(&sp, s, sizeof(sp));
                std::memcpy(&dp, d, sizeof(dp));
                U32x8 ia = 255 - (sp >> 24);
                auto mul = [ia](U32x8 c) { U32x8 t = c * ia + 128; return (t + (t >> 8)) >> 8; };
                U32x8 r = ((sp >> 16) & 0xff) + mul((dp >> 16) & 0xff);
                U32x8 g = ((sp >> 8) & 0xff) + mul((dp >> 8) & 0xff);
                U32x8 b = (sp & 0xff) + mul(dp & 0xff);
                U32x8 a = (sp >> 24) + mul(dp >> 24);
                U32x8 out = (a << 24) | (r << 16) | (g << 8) | b;
                std::memcpy(d, &out, sizeof(out));
            }

            for(; x < x1; x++, s++, d++) {
                uint32_t sp = *s;
                uint32_t sa = chA(sp);
                if(sa == 255) {
                    *d = sp;
                } else if(sp != 0) {
                    uint32_t dp = *d;
                    uint32_t ia = 255 - sa;
                    auto mul = [ia](uint32_t c) { uint32_t t = c * ia + 128; return (t + (t >> 8)) >> 8; };
                    *d = pack(chR(sp) + mul(chR(dp)), chG(sp) + mul(chG(dp)), chB(sp) + mul(chB(dp)), sa + mul(chA(dp)));
                }
            }
        }

        return;
    }

    auto target = plutovg_surface_create_for_data(reinterpret_cast<unsigned char*>(dst.px.data()), dst.w, dst.h, dst.w * 4);
    auto source = plutovg_surface_create_for_data(reinterpret_cast<unsigned char*>(const_cast<uint32_t*>(src.px.data())), src.w, src.h, src.w * 4);
    auto canvas = plutovg_canvas_create(target);
    plutovg_matrix_t matrix = { 1, 0, 0, 1, static_cast<float>(dx), static_cast<float>(dy) };
    plutovg_canvas_set_texture(canvas, source, PLUTOVG_TEXTURE_TYPE_PLAIN, 1.f, &matrix);
    plutovg_canvas_set_operator(canvas, static_cast<plutovg_operator_t>(op));
    plutovg_canvas_fill_rect(canvas, dx, dy, src.w, src.h);
    plutovg_canvas_destroy(canvas);
    plutovg_surface_destroy(source);
    plutovg_surface_destroy(target);
}

// --- geometry -------------------------------------------------------------------------

struct Scale {
    float sx, sy;
};

// tiny-skia's `Transform::get_scale`.
Scale getScale(const Transform& ts)
{
    const auto& m = ts.matrix();
    return { std::sqrt(m.a * m.a + m.c * m.c), std::sqrt(m.b * m.b + m.d * m.d) };
}

// `NonZeroRect::transform(ts).to_int_rect()`.
IntRect toIntRect(const Rect& rect, const Transform& ts)
{
    auto r = ts.mapRect(rect);
    IntRect out;
    out.x = static_cast<int>(std::floor(r.x));
    out.y = static_cast<int>(std::floor(r.y));
    out.w = std::max(1, static_cast<int>(std::ceil(r.w)));
    out.h = std::max(1, static_cast<int>(std::ceil(r.h)));
    return out;
}

bool fitToRect(const IntRect& r, const IntRect& bounds, IntRect& out)
{
    int left = std::max(r.x, bounds.x);
    int top = std::max(r.y, bounds.y);
    int right = std::min(r.right(), bounds.right());
    int bottom = std::min(r.bottom(), bounds.bottom());
    if(right <= left || bottom <= top)
        return false;
    out = { left, top, right - left, bottom - top };
    return true;
}

// --- blur -----------------------------------------------------------------------------

// `x += 12582912.0; x -= 12582912.0`: round half to even in f32.
// (Not folded: lunasvg is compiled without -ffast-math.)
inline float roundEven(float x)
{
    float t = x + 12582912.f;
    return t - 12582912.f;
}

void createBoxGauss(float sigma, int sizes[5])
{
    const int steps = 5;
    if(sigma > 0.f) {
        float n = steps;
        float wIdeal = std::sqrt(12.f * sigma * sigma / n + 1.f);
        wIdeal = std::sqrt(12.f * sigma * sigma / n) + 1.f;
        int wl = static_cast<int>(std::floor(wIdeal));
        if(wl % 2 == 0)
            wl -= 1;
        int wu = wl + 2;
        float wlf = wl;
        float mIdeal = (12.f * sigma * sigma - n * wlf * wlf - 4.f * n * wlf - 3.f * n) / (-4.f * wlf - 4.f);
        int m = static_cast<int>(std::round(mIdeal));
        for(int i = 0; i < steps; i++)
            sizes[i] = i < m ? wl : wu;
    } else {
        for(int i = 0; i < steps; i++) {
            sizes[i] = 1;
        }
    }
}

// resvg's box_blur_vert / box_blur_horz: running sums with transparent
// pixels outside, each channel `round_even(sum * (1 / (2r + 1)))`, on
// vectors of channels. The vertical pass walks rows with one running sum
// per column; the horizontal pass takes the differences of a row's prefix
// sums. Both read memory in order, and the sums are exact integers, so
// every channel is the scalar version's.
typedef int32_t I32x16 __attribute__((vector_size(64)));
typedef float F32x16 __attribute__((vector_size(64)));
typedef uint8_t U8x16 __attribute__((vector_size(16)));
typedef int32_t I32x4 __attribute__((vector_size(16)));
typedef uint8_t U8x4 __attribute__((vector_size(4)));

inline U8x16 boxOut(I32x16 sum, float iarr)
{
    F32x16 v = __builtin_convertvector(sum, F32x16) * iarr;
    v = (v + 12582912.f) - 12582912.f;
    v = v < 255.f ? v : 255.f;
    return __builtin_convertvector(__builtin_convertvector(v, I32x16), U8x16);
}

inline uint8_t boxOut1(int32_t sum, float iarr) { return static_cast<uint8_t>(toU8(roundEven(sum * iarr))); }

inline U8x16 load16(const uint8_t* p)
{
    U8x16 v;
    std::memcpy(&v, p, 16);
    return v;
}

inline I32x16 loadI32x16(const int32_t* p)
{
    I32x16 v;
    std::memcpy(&v, p, sizeof(v));
    return v;
}

void boxVertical(const uint32_t* src, uint32_t* dst, int w, int h, int radius, std::vector<int32_t>& sums)
{
    const size_t n = static_cast<size_t>(w) * 4;
    const float iarr = 1.f / (radius + radius + 1);
    sums.assign(n, 0);
    auto row = [&](int y) { return reinterpret_cast<const uint8_t*>(src + static_cast<size_t>(y) * w); };
    for(int j = 0; j < std::min(radius, h); j++) {
        const uint8_t* r = row(j);
        for(size_t k = 0; k < n; k++)
            sums[k] += r[k];
    }

    static const uint8_t zeros[16] = {};
    for(int i = 0; i < h; i++) {
        int add = i + radius, sub = i - radius - 1;
        // (a missing row adds or subtracts nothing)
        const uint8_t* a = add < h ? row(add) : nullptr;
        const uint8_t* b = sub >= 0 ? row(sub) : nullptr;
        uint8_t* out = reinterpret_cast<uint8_t*>(dst + static_cast<size_t>(i) * w);
        int32_t* sum = sums.data();
        size_t k = 0;
        for(; k + 16 <= n; k += 16) {
            I32x16 v = loadI32x16(sum + k);
            v += __builtin_convertvector(load16(a ? a + k : zeros), I32x16);
            v -= __builtin_convertvector(load16(b ? b + k : zeros), I32x16);
            std::memcpy(sum + k, &v, sizeof(v));
            U8x16 o = boxOut(v, iarr);
            std::memcpy(out + k, &o, 16);
        }

        for(; k < n; k++) {
            sum[k] += (a ? a[k] : 0) - (b ? b[k] : 0);
            out[k] = boxOut1(sum[k], iarr);
        }
    }
}

// out[i] = S[min(i + r, w - 1)] - S[i - r - 1] for the prefix sums S of a
// row (S[-1] = 0): with the sums stored r + 1 places to the right, after
// zeros, and the last one repeated r times, out[i] = P[i + 2r + 1] - P[i].
void boxHorizontal(const uint32_t* src, uint32_t* dst, int w, int h, int radius, std::vector<int32_t>& prefix)
{
    const float iarr = 1.f / (radius + radius + 1);
    const size_t pad = static_cast<size_t>(radius) + 1;
    const size_t len = static_cast<size_t>(w) + 2 * pad;
    prefix.assign(len * 4, 0);
    const size_t span = static_cast<size_t>(radius) * 2 + 1;
    for(int y = 0; y < h; y++) {
        const uint8_t* s = reinterpret_cast<const uint8_t*>(src + static_cast<size_t>(y) * w);
        uint8_t* out = reinterpret_cast<uint8_t*>(dst + static_cast<size_t>(y) * w);
        int32_t* P = prefix.data();
        I32x4 c = {};
        for(int x = 0; x < w; x++) {
            U8x4 px;
            std::memcpy(&px, s + x * 4, 4);
            c += __builtin_convertvector(px, I32x4);
            std::memcpy(P + (pad + x) * 4, &c, sizeof(c));
        }

        for(size_t x = pad + w; x < len; x++) {
            std::memcpy(P + x * 4, &c, sizeof(c));
        }

        const size_t n = static_cast<size_t>(w) * 4;
        size_t k = 0;
        for(; k + 16 <= n; k += 16) {
            I32x16 v = loadI32x16(P + k + span * 4) - loadI32x16(P + k);
            U8x16 o = boxOut(v, iarr);
            std::memcpy(out + k, &o, 16);
        }

        for(; k < n; k++)
            out[k] = boxOut1(P[k + span * 4] - P[k], iarr);
    }
}

void boxBlur(double sigmaX, double sigmaY, Pixmap& pix)
{
    int boxesH[5], boxesV[5];
    createBoxGauss(static_cast<float>(sigmaX), boxesH);
    createBoxGauss(static_cast<float>(sigmaY), boxesV);
    std::vector<uint32_t> back(pix.px.size());
    std::vector<int32_t> sums;
    std::vector<int32_t> prefix;
    const int w = pix.w, h = pix.h;
    for(int step = 0; step < 5; step++) {
        int rh = (boxesH[step] - 1) / 2;
        int rv = (boxesV[step] - 1) / 2;
        // vertical: front -> back
        if(rv == 0) {
            back = pix.px;
        } else {
            boxVertical(pix.px.data(), back.data(), w, h, rv, sums);
        }

        // horizontal: back -> front
        if(rh == 0) {
            pix.px = back;
        } else {
            boxHorizontal(back.data(), pix.px.data(), w, h, rh, prefix);
        }
    }
}

void iirCoefficients(double sigma, int steps, double& lambda, double& dnu)
{
    lambda = (sigma * sigma) / (2.0 * steps);
    dnu = (1.0 + 2.0 * lambda - std::sqrt(1.0 + 4.0 * lambda)) / (2.0 * lambda);
}

void iirBlur(double sigmaX, double sigmaY, Pixmap& pix)
{
    const int steps = 4;
    const size_t w = pix.w, h = pix.h;
    std::vector<double> buf(w * h);
    for(int channel = 0; channel < 4; channel++) {
        int shift = channel == 0 ? 16 : channel == 1 ? 8 : channel == 2 ? 0 : 24;
        for(size_t i = 0; i < buf.size(); i++)
            buf[i] = ((pix.px[i] >> shift) & 0xff) / 255.0;
        double lambdaX = 1.0, dnuX = 1.0, lambdaY = 1.0, dnuY = 1.0;
        if(sigmaX > 0.0 && w > 0) {
            iirCoefficients(sigmaX, steps, lambdaX, dnuX);
            // Eight rows at a time, so that their (serial) recurrences overlap;
            // each row sees the same operations in the same order.
            const size_t block = 8;
            for(size_t y0 = 0; y0 < h; y0 += block) {
                const size_t n = std::min(block, h - y0);
                double* rows = &buf[y0 * w];
                for(int s = 0; s < steps; s++) {
                    for(size_t x = 1; x < w; x++) {
                        for(size_t r = 0; r < n; r++) {
                            rows[r * w + x] += dnuX * rows[r * w + x - 1];
                        }
                    }

                    for(size_t x = w - 1; x > 0; x--) {
                        for(size_t r = 0; r < n; r++) {
                            rows[r * w + x - 1] += dnuX * rows[r * w + x];
                        }
                    }
                }
            }
        }

        if(sigmaY > 0.0 && h > 0) {
            // Row by row, all columns at once: each column sees the same
            // operations in the same order as one column at a time.
            iirCoefficients(sigmaY, steps, lambdaY, dnuY);
            for(int s = 0; s < steps; s++) {
                for(size_t y = 1; y < h; y++) {
                    double* row = &buf[y * w];
                    const double* prev = row - w;
                    for(size_t x = 0; x < w; x++)
                        row[x] += dnuY * prev[x];
                }

                for(size_t y = h - 1; y > 0; y--) {
                    double* prev = &buf[(y - 1) * w];
                    const double* row = prev + w;
                    for(size_t x = 0; x < w; x++) {
                        prev[x] += dnuY * row[x];
                    }
                }
            }
        }

        double postScale = std::pow(std::sqrt(dnuX * dnuY) / std::sqrt(lambdaX * lambdaY), 2 * steps);
        for(size_t i = 0; i < buf.size(); i++) {
            double v = buf[i] * postScale * 255.0;
            uint32_t c = !(v > 0.0) ? 0 : v >= 255.0 ? 255 : static_cast<uint32_t>(v);
            pix.px[i] = (pix.px[i] & ~(0xffu << shift)) | (c << shift);
        }
    }
}

// resvg's `resolve_std_dev`: false when the blur does nothing.
bool resolveStdDev(float stdX, float stdY, const Transform& ts, double& outX, double& outY, bool& useBox)
{
    auto s = getScale(ts);
    float x = stdX * s.sx, y = stdY * s.sy;
    if(std::fabs(x) <= 4 * 1.1920929e-7f && std::fabs(y) <= 4 * 1.1920929e-7f)
        return false;
    if(x < 0.05f)
        x = 0.f;
    if(y < 0.05f)
        y = 0.f;
    useBox = x >= 2.f || y >= 2.f;
    outX = x;
    outY = y;
    return true;
}

void blur(Pixmap& pix, double sx, double sy, bool useBox)
{
    if(useBox) {
        boxBlur(sx, sy, pix);
    } else {
        iirBlur(sx, sy, pix);
    }
}

// --- the other primitives ----------------------------------------------------------

uint32_t premultipliedColor(const Color& color, float opacity)
{
    // tiny-skia: Color::from_rgba8(r, g, b, opacity.to_u8()), premultiplied.
    uint32_t a8 = static_cast<uint32_t>(std::lround(bound(0.f, opacity, 1.f) * 255.f));
    float a = a8 / 255.f;
    return pack(toU8(color.red() * a + 0.5f), toU8(color.green() * a + 0.5f), toU8(color.blue() * a + 0.5f), a8);
}

float transfer(const TransferFunction& func, uint32_t c8)
{
    float c = c8 / 255.f;
    switch(func.type) {
    case TransferFunction::Identity:
        break;
    case TransferFunction::Table: {
        size_t n = func.values.size() - 1;
        size_t k = std::min(static_cast<size_t>(std::floor(c * n)), n);
        if(k == n) {
            c = func.values[k];
        } else {
            float vk = func.values[k], vk1 = func.values[k + 1];
            c = vk + (c - static_cast<float>(k) / n) * n * (vk1 - vk);
        }

        break;
    }
    case TransferFunction::Discrete: {
        size_t n = func.values.size();
        size_t k = static_cast<size_t>(std::floor(c * n));
        c = func.values[std::min(k, n - 1)];
        break;
    }
    case TransferFunction::Linear:
        c = func.slope * c + func.intercept;
        break;
    case TransferFunction::Gamma:
        c = func.amplitude * std::pow(c, func.exponent) + func.offset;
        break;
    }

    return bound(0.f, c, 1.f) * 255.f;
}

bool isDummy(const TransferFunction& func)
{
    switch(func.type) {
    case TransferFunction::Identity: return true;
    case TransferFunction::Table:
    case TransferFunction::Discrete: return func.values.empty();
    default: return false;
    }
}

void componentTransfer(const FilterPrimitive& fe, Pixmap& pix)
{
    bool r = !isDummy(fe.funcR), g = !isDummy(fe.funcG), b = !isDummy(fe.funcB), a = !isDummy(fe.funcA);
    for(auto& p : pix.px) {
        uint32_t pr = chR(p), pg = chG(p), pb = chB(p), pa = chA(p);
        if(r) pr = toU8(transfer(fe.funcR, pr));
        if(b) pb = toU8(transfer(fe.funcB, pb));
        if(g) pg = toU8(transfer(fe.funcG, pg));
        if(a) pa = toU8(transfer(fe.funcA, pa));
        p = pack(pr, pg, pb, pa);
    }
}

inline uint32_t fromNormalized(float c) { return toU8(bound(0.f, c, 1.f) * 255.f); }

void colorMatrix(const FilterPrimitive& fe, Pixmap& pix)
{
    float m[9];
    switch(fe.matrixKind) {
    case 0: {
        const auto& k = fe.values;
        for(auto& p : pix.px) {
            float r = chR(p) / 255.f, g = chG(p) / 255.f, b = chB(p) / 255.f, a = chA(p) / 255.f;
            float nr = r * k[0] + g * k[1] + b * k[2] + a * k[3] + k[4];
            float ng = r * k[5] + g * k[6] + b * k[7] + a * k[8] + k[9];
            float nb = r * k[10] + g * k[11] + b * k[12] + a * k[13] + k[14];
            float na = r * k[15] + g * k[16] + b * k[17] + a * k[18] + k[19];
            p = pack(fromNormalized(nr), fromNormalized(ng), fromNormalized(nb), fromNormalized(na));
        }

        return;
    }
    case 1: {
        float v = std::max(fe.values[0], 0.f);
        float t[9] = {
            0.213f + 0.787f * v, 0.715f - 0.715f * v, 0.072f - 0.072f * v,
            0.213f - 0.213f * v, 0.715f + 0.285f * v, 0.072f - 0.072f * v,
            0.213f - 0.213f * v, 0.715f - 0.715f * v, 0.072f + 0.928f * v
        };

        std::memcpy(m, t, sizeof(m));
        break;
    }
    case 2: {
        float angle = fe.values[0] * 3.14159265358979f / 180.f;
        float a1 = std::cos(angle), a2 = std::sin(angle);
        float t[9] = {
            0.213f + 0.787f * a1 - 0.213f * a2, 0.715f - 0.715f * a1 - 0.715f * a2, 0.072f - 0.072f * a1 + 0.928f * a2,
            0.213f - 0.213f * a1 + 0.143f * a2, 0.715f + 0.285f * a1 + 0.140f * a2, 0.072f - 0.072f * a1 - 0.283f * a2,
            0.213f - 0.213f * a1 - 0.787f * a2, 0.715f - 0.715f * a1 + 0.715f * a2, 0.072f + 0.928f * a1 + 0.072f * a2
        };

        std::memcpy(m, t, sizeof(m));
        break;
    }
    default:
        for(auto& p : pix.px) {
            float r = chR(p) / 255.f, g = chG(p) / 255.f, b = chB(p) / 255.f;
            p = pack(0, 0, 0, fromNormalized(r * 0.2125f + g * 0.7154f + b * 0.0721f));
        }

        return;
    }

    for(auto& p : pix.px) {
        float r = chR(p) / 255.f, g = chG(p) / 255.f, b = chB(p) / 255.f;
        p = pack(fromNormalized(r * m[0] + g * m[1] + b * m[2]), fromNormalized(r * m[3] + g * m[4] + b * m[5]), fromNormalized(r * m[6] + g * m[7] + b * m[8]), chA(p));
    }
}

void convolveMatrix(const FilterPrimitive& fe, Pixmap& pix)
{
    const int w = pix.w, h = pix.h;
    std::vector<uint32_t> out(pix.px.size());
    for(int y = 0; y < h; y++) {
        for(int x = 0; x < w; x++) {
            float nr = 0, ng = 0, nb = 0, na = 0;
            for(int oy = 0; oy < fe.orderY; oy++) {
                for(int ox = 0; ox < fe.orderX; ox++) {
                    int tx = x - fe.targetX + ox;
                    int ty = y - fe.targetY + oy;
                    if(fe.edgeMode == 2) {
                        if(tx < 0 || tx >= w || ty < 0 || ty >= h)
                            continue;
                    } else if(fe.edgeMode == 0) {
                        tx = std::clamp(tx, 0, w - 1);
                        ty = std::clamp(ty, 0, h - 1);
                    } else {
                        while(tx < 0) tx += w;
                        tx %= w;
                        while(ty < 0) ty += h;
                        ty %= h;
                    }

                    // The kernel is applied rotated by 180 degrees.
                    float k = fe.values[(fe.orderY - oy - 1) * fe.orderX + (fe.orderX - ox - 1)];
                    uint32_t p = pix.px[static_cast<size_t>(ty) * w + tx];
                    nr += chR(p) / 255.f * k;
                    ng += chG(p) / 255.f * k;
                    nb += chB(p) / 255.f * k;
                    if(!fe.preserveAlpha) {
                        na += chA(p) / 255.f * k;
                    }
                }
            }

            uint32_t in = pix.px[static_cast<size_t>(y) * w + x];
            if(fe.preserveAlpha) {
                na = chA(in) / 255.f;
            } else {
                na = na / fe.divisor + fe.bias;
            }

            float boundedA = bound(0.f, na, 1.f);
            auto calc = [&](float v) {
                v = v / fe.divisor + fe.bias * na;
                v = fe.preserveAlpha ? bound(0.f, v, 1.f) * boundedA : bound(0.f, v, boundedA);
                return toU8(v * 255.f + 0.5f);
            };

            out[static_cast<size_t>(y) * w + x] = pack(calc(nr), calc(ng), calc(nb), toU8(boundedA * 255.f + 0.5f));
        }
    }

    pix.px.swap(out);
}

// Erode / dilate; a rectangle's min / max is separable, so this is the
// same as resvg's per-pixel scan, done in two passes.
void morphology(int op, float rxf, float ryf, Pixmap& pix)
{
    const int w = pix.w, h = pix.h;
    int rx = std::min(static_cast<int>(std::round(rxf)), w - 1);
    int ry = std::min(static_cast<int>(std::round(ryf)), h - 1);
    bool erode = op == 0;
    auto combine = [erode](uint32_t a, uint32_t b) {
        auto f = [erode](uint32_t x, uint32_t y) { return erode ? std::min(x, y) : std::max(x, y); };
        return pack(f(chR(a), chR(b)), f(chG(a), chG(b)), f(chB(a), chB(b)), f(chA(a), chA(b)));
    };

    const uint32_t init = erode ? 0xffffffffu : 0u;
    std::vector<uint32_t> tmp(pix.px.size());
    for(int y = 0; y < h; y++) {
        const uint32_t* row = &pix.px[static_cast<size_t>(y) * w];
        uint32_t* dst = &tmp[static_cast<size_t>(y) * w];
        for(int x = 0; x < w; x++) {
            uint32_t v = init;
            int x0 = std::max(0, x - rx), x1 = std::min(w - 1, x + rx);
            for(int tx = x0; tx <= x1; tx++)
                v = combine(v, row[tx]);
            dst[x] = v;
        }
    }

    for(int x = 0; x < w; x++) {
        for(int y = 0; y < h; y++) {
            uint32_t v = init;
            int y0 = std::max(0, y - ry), y1 = std::min(h - 1, y + ry);
            for(int ty = y0; ty <= y1; ty++)
                v = combine(v, tmp[static_cast<size_t>(ty) * w + x]);
            pix.px[static_cast<size_t>(y) * w + x] = v;
        }
    }
}

void displacementMap(const FilterPrimitive& fe, float sx, float sy, const Pixmap& src, const Pixmap& map, Pixmap& dst)
{
    const int w = src.w, h = src.h;
    auto channel = [](uint32_t p, int c) {
        switch(c) {
        case 0: return chR(p);
        case 1: return chG(p);
        case 2: return chB(p);
        default: return chA(p);
        }
    };

    for(int y = 0; y < h; y++) {
        for(int x = 0; x < w; x++) {
            uint32_t p = map.px[static_cast<size_t>(y) * w + x];
            float dx = channel(p, fe.xChannel) / 255.f - 0.5f;
            float dy = channel(p, fe.yChannel) / 255.f - 0.5f;
            // (resvg applies the scale twice.)
            int ox = static_cast<int>(std::round(x + dx * sx * fe.scale));
            int oy = static_cast<int>(std::round(y + dy * sy * fe.scale));
            if(ox >= 0 && ox < w && oy >= 0 && oy < h)
                dst.px[static_cast<size_t>(y) * w + x] = src.px[static_cast<size_t>(oy) * w + ox];
        }
    }
}

// --- turbulence -----------------------------------------------------------------------

constexpr int kRandM = 2147483647;
constexpr int kRandA = 16807;
constexpr int kRandQ = 127773;
constexpr int kRandR = 2836;
constexpr int kBSize = 0x100;
constexpr int kBLen = kBSize + kBSize + 2;
constexpr int kBM = 0xff;
constexpr int kPerlinN = 0x1000;

struct StitchInfo {
    int width, height, wrapX, wrapY;
};

int turbRandom(int seed)
{
    int result = kRandA * (seed % kRandQ) - kRandR * (seed / kRandQ);
    if(result <= 0)
        result += kRandM;
    return result;
}

struct Turbulence {
    int lattice[kBLen];
    double gradient[4][kBLen][2];

    explicit Turbulence(int seed)
    {
        if(seed <= 0)
            seed = -(seed % (kRandM - 1)) + 1;
        if(seed > kRandM - 1)
            seed = kRandM - 1;
        for(int k = 0; k < 4; k++) {
            for(int i = 0; i < kBSize; i++) {
                lattice[i] = i;
                for(int j = 0; j < 2; j++) {
                    seed = turbRandom(seed);
                    gradient[k][i][j] = static_cast<double>((seed % (kBSize + kBSize)) - kBSize) / kBSize;
                }

                double s = std::sqrt(gradient[k][i][0] * gradient[k][i][0] + gradient[k][i][1] * gradient[k][i][1]);
                gradient[k][i][0] /= s;
                gradient[k][i][1] /= s;
            }
        }

        for(int i = kBSize - 1; i >= 1; i--) {
            int k = lattice[i];
            seed = turbRandom(seed);
            int j = seed % kBSize;
            lattice[i] = lattice[j];
            lattice[j] = k;
        }

        for(int i = 0; i < kBSize + 2; i++) {
            lattice[kBSize + i] = lattice[i];
            for(int k = 0; k < 4; k++) {
                for(int j = 0; j < 2; j++) {
                    gradient[k][kBSize + i][j] = gradient[k][i][j];
                }
            }
        }
    }

    static double sCurve(double t) { return t * t * (3.0 - 2.0 * t); }
    static double lerp(double t, double a, double b) { return a + t * (b - a); }

    double noise2(int channel, double x, double y, const StitchInfo* stitch) const
    {
        double t = x + kPerlinN;
        int bx0 = static_cast<int>(t);
        int bx1 = bx0 + 1;
        double rx0 = t - static_cast<double>(static_cast<long long>(t));
        double rx1 = rx0 - 1.0;
        t = y + kPerlinN;
        int by0 = static_cast<int>(t);
        int by1 = by0 + 1;
        double ry0 = t - static_cast<double>(static_cast<long long>(t));
        double ry1 = ry0 - 1.0;
        if(stitch) {
            if(bx0 >= stitch->wrapX) bx0 -= stitch->width;
            if(bx1 >= stitch->wrapX) bx1 -= stitch->width;
            if(by0 >= stitch->wrapY) by0 -= stitch->height;
            if(by1 >= stitch->wrapY) by1 -= stitch->height;
        }

        bx0 &= kBM;
        bx1 &= kBM;
        by0 &= kBM;
        by1 &= kBM;
        int i = lattice[bx0];
        int j = lattice[bx1];
        int b00 = lattice[i + by0];
        int b10 = lattice[j + by0];
        int b01 = lattice[i + by1];
        int b11 = lattice[j + by1];
        double sx = sCurve(rx0);
        double sy = sCurve(ry0);
        const double* q = gradient[channel][b00];
        double u = rx0 * q[0] + ry0 * q[1];
        q = gradient[channel][b10];
        double v = rx1 * q[0] + ry0 * q[1];
        double a = lerp(sx, u, v);
        q = gradient[channel][b01];
        u = rx0 * q[0] + ry1 * q[1];
        q = gradient[channel][b11];
        v = rx1 * q[0] + ry1 * q[1];
        double b = lerp(sx, u, v);
        return lerp(sy, a, b);
    }

    double turbulence(int channel, double x, double y, double tileX, double tileY, double tileW, double tileH,
        double bfx, double bfy, int octaves, bool fractal, bool doStitch) const
    {
        StitchInfo info;
        StitchInfo* stitch = nullptr;
        if(doStitch) {
            if(std::fabs(bfx) > 4 * 1.1920929e-7) {
                double lo = std::floor(tileW * bfx) / tileW;
                double hi = std::ceil(tileW * bfx) / tileW;
                bfx = bfx / lo < hi / bfx ? lo : hi;
            }

            if(std::fabs(bfy) > 4 * 1.1920929e-7) {
                double lo = std::floor(tileH * bfy) / tileH;
                double hi = std::ceil(tileH * bfy) / tileH;
                bfy = bfy / lo < hi / bfy ? lo : hi;
            }

            info.width = static_cast<int>(tileW * bfx + 0.5);
            info.height = static_cast<int>(tileH * bfy + 0.5);
            info.wrapX = static_cast<int>(tileX * bfx + kPerlinN + info.width);
            info.wrapY = static_cast<int>(tileY * bfy + kPerlinN + info.height);
            stitch = &info;
        }

        double sum = 0.0;
        x *= bfx;
        y *= bfy;
        double ratio = 1.0;
        for(int i = 0; i < octaves; i++) {
            double n = noise2(channel, x, y, stitch);
            sum += fractal ? n / ratio : std::fabs(n) / ratio;
            x *= 2.0;
            y *= 2.0;
            ratio *= 2.0;
            if(stitch) {
                stitch->width *= 2;
                stitch->wrapX = 2 * stitch->wrapX - kPerlinN;
                stitch->height *= 2;
                stitch->wrapY = 2 * stitch->wrapY - kPerlinN;
            }
        }

        return sum;
    }
};

void turbulence(const FilterPrimitive& fe, double offsetX, double offsetY, double sx, double sy, Pixmap& pix)
{
    auto turb = std::make_unique<Turbulence>(fe.seed);
    bool fractal = fe.op == 1;
    for(int y = 0; y < pix.h; y++) {
        for(int x = 0; x < pix.w; x++) {
            double tx = (x + offsetX) / sx, ty = (y + offsetY) / sy;
            uint32_t c[4];
            for(int channel = 0; channel < 4; channel++) {
                double n = turb->turbulence(channel, tx, ty, x, y, pix.w, pix.h, fe.baseFrequencyX, fe.baseFrequencyY, fe.numOctaves, fractal, fe.stitchTiles);
                n = fractal ? (n * 255.0 + 255.0) / 2.0 : n * 255.0;
                c[channel] = toU8(bound(0.f, static_cast<float>(n), 255.f) + 0.5f);
            }

            pix.px[static_cast<size_t>(y) * pix.w + x] = pack(c[0], c[1], c[2], c[3]);
        }
    }
}

// --- lighting -------------------------------------------------------------------------

struct Vec3 {
    float x, y, z;
    Vec3 operator+(const Vec3& o) const { return { x + o.x, y + o.y, z + o.z }; }
    Vec3 operator-(const Vec3& o) const { return { x - o.x, y - o.y, z - o.z }; }
    float dot(const Vec3& o) const { return x * o.x + y * o.y + z * o.z; }
    float length() const { return std::sqrt(x * x + y * y + z * z); }
    Vec3 normalized() const
    {
        float l = length();
        if(std::fabs(l) <= 4 * 1.1920929e-7f)
            return *this;
        return { x / l, y / l, z / l };
    }
};

struct Normal {
    float fx, fy;
    float nx, ny;
};

inline int alphaAt(const Pixmap& img, int x, int y) { return static_cast<int>(chA(img.px[static_cast<size_t>(y) * img.w + x])); }

Normal makeNormal(float fx, float fy, int nx, int ny) { return { fx, fy, static_cast<float>(-nx), static_cast<float>(-ny) }; }

Normal surfaceNormal(const Pixmap& img, int x, int y)
{
    const int w = img.w, h = img.h;
    const float f12 = 1.f / 2.f, f13 = 1.f / 3.f, f14 = 1.f / 4.f, f23 = 2.f / 3.f;
    auto a = [&](int px, int py) { return alphaAt(img, px, py); };
    bool left = x == 0, right = x == w - 1, top = y == 0, bottom = y == h - 1;
    if(top && left) {
        int c = a(0, 0), r = a(1, 0), b = a(0, 1), br = a(1, 1);
        return makeNormal(f23, f23, -2 * c + 2 * r - b + br, -2 * c - r + 2 * b + br);
    }

    if(top && right) {
        int l = a(w - 2, 0), c = a(w - 1, 0), bl = a(w - 2, 1), b = a(w - 1, 1);
        return makeNormal(f23, f23, -2 * l + 2 * c - bl + b, -l - 2 * c + bl + 2 * b);
    }

    if(bottom && left) {
        int t = a(0, h - 2), tr = a(1, h - 2), c = a(0, h - 1), r = a(1, h - 1);
        return makeNormal(f23, f23, -t + tr - 2 * c + 2 * r, -2 * t - tr + 2 * c + r);
    }

    if(bottom && right) {
        int tl = a(w - 2, h - 2), t = a(w - 1, h - 2), l = a(w - 2, h - 1), c = a(w - 1, h - 1);
        return makeNormal(f23, f23, -tl + t - 2 * l + 2 * c, -tl - 2 * t + l + 2 * c);
    }

    if(top) {
        int l = a(x - 1, 0), c = a(x, 0), r = a(x + 1, 0), bl = a(x - 1, 1), b = a(x, 1), br = a(x + 1, 1);
        return makeNormal(f13, f12, -2 * l + 2 * r - bl + br, -l - 2 * c - r + bl + 2 * b + br);
    }

    if(bottom) {
        int tl = a(x - 1, h - 2), t = a(x, h - 2), tr = a(x + 1, h - 2), l = a(x - 1, h - 1), c = a(x, h - 1), r = a(x + 1, h - 1);
        return makeNormal(f13, f12, -tl + tr - 2 * l + 2 * r, -tl - 2 * t - tr + l + 2 * c + r);
    }

    if(left) {
        int t = a(0, y - 1), tr = a(1, y - 1), c = a(0, y), r = a(1, y), b = a(0, y + 1), br = a(1, y + 1);
        return makeNormal(f12, f13, -t + tr - 2 * c + 2 * r - b + br, -2 * t - tr + 2 * b + br);
    }

    if(right) {
        int tl = a(w - 2, y - 1), t = a(w - 1, y - 1), l = a(w - 2, y), c = a(w - 1, y), bl = a(w - 2, y + 1), b = a(w - 1, y + 1);
        return makeNormal(f12, f13, -tl + t - 2 * l + 2 * c - bl + b, -tl - 2 * t + bl + 2 * b);
    }

    int tl = a(x - 1, y - 1), t = a(x, y - 1), tr = a(x + 1, y - 1), l = a(x - 1, y), r = a(x + 1, y);
    int bl = a(x - 1, y + 1), b = a(x, y + 1), br = a(x + 1, y + 1);
    return makeNormal(f14, f14, -tl + tr - 2 * l + 2 * r - bl + br, -tl - 2 * t - tr + bl + 2 * b + br);
}

void lighting(const FilterPrimitive& fe, const LightSource& light, const Pixmap& src, Pixmap& dst)
{
    if(src.w < 3 || src.h < 3)
        return;
    bool specular = fe.type == FilterPrimitive::SpecularLighting;
    const float deg = 3.14159265358979f / 180.f;
    Vec3 lightVector = { 1.f, 1.f, 1.f };
    if(light.type == LightSource::Distant) {
        float az = light.azimuth * deg, el = light.elevation * deg;
        lightVector = { std::cos(az) * std::cos(el), std::sin(az) * std::cos(el), std::sin(el) };
    }

    auto approxZero2 = [](float x, float y) { return std::fabs(x) <= 4 * 1.1920929e-7f && std::fabs(y) <= 4 * 1.1920929e-7f; };
    auto lightFactor = [&](const Normal& normal, const Vec3& l) -> float {
        if(!specular) {
            float k;
            if(approxZero2(normal.nx, normal.ny)) {
                k = l.z;
            } else {
                float nx = normal.nx * (fe.surfaceScale / 255.f) * normal.fx;
                float ny = normal.ny * (fe.surfaceScale / 255.f) * normal.fy;
                Vec3 n = { nx, ny, 1.f };
                k = n.dot(l) / n.length();
            }

            return fe.lightingConstant * k;
        }

        Vec3 hv = l + Vec3{ 0.f, 0.f, 1.f };
        float hl = hv.length();
        if(std::fabs(hl) <= 4 * 1.1920929e-7f)
            return 0.f;
        float nDotH;
        if(approxZero2(normal.nx, normal.ny)) {
            nDotH = hv.z / hl;
        } else {
            float nx = normal.nx * (fe.surfaceScale / 255.f) * normal.fx;
            float ny = normal.ny * (fe.surfaceScale / 255.f) * normal.fy;
            Vec3 n = { nx, ny, 1.f };
            nDotH = n.dot(hv) / n.length() / hl;
        }

        float k = std::fabs(fe.specularExponent - 1.f) <= 4 * 1.1920929e-7f ? nDotH : std::pow(nDotH, fe.specularExponent);
        return fe.lightingConstant * k;
    };

    Vec3 spotDirection = { 0, 0, 0 };
    float coneCos = 0.f;
    if(light.type == LightSource::Spot) {
        Vec3 origin = { light.x, light.y, light.z };
        spotDirection = (Vec3{ light.pointsAtX, light.pointsAtY, light.pointsAtZ } - origin).normalized();
        if(light.hasConeAngle)
            coneCos = std::cos(light.limitingConeAngle * deg);
    }

    auto calc = [&](int x, int y) {
        Normal normal = surfaceNormal(src, x, y);
        if(light.type != LightSource::Distant) {
            float nz = alphaAt(src, x, y) / 255.f * fe.surfaceScale;
            Vec3 origin = { light.x, light.y, light.z };
            lightVector = (origin - Vec3{ static_cast<float>(x), static_cast<float>(y), nz }).normalized();
        }

        float cr = fe.lightingColor.red(), cg = fe.lightingColor.green(), cb = fe.lightingColor.blue();
        if(light.type == LightSource::Spot) {
            float minusLDotS = -lightVector.dot(spotDirection);
            if(minusLDotS <= 0.f || (light.hasConeAngle && minusLDotS < coneCos)) {
                cr = cg = cb = 0.f;
            } else {
                float factor = std::pow(minusLDotS, light.specularExponent);
                auto compute = [factor](float c) { return static_cast<float>(toU8(bound(0.f, c * factor, 255.f) + 0.5f)); };
                cr = compute(cr);
                cg = compute(cg);
                cb = compute(cb);
            }
        }

        float factor = lightFactor(normal, lightVector);
        auto compute = [factor](float c) { return toU8(bound(0.f, c * factor, 255.f) + 0.5f); };
        uint32_t r = compute(cr), g = compute(cg), b = compute(cb);
        uint32_t a = specular ? std::max(std::max(r, g), b) : 255;
        dst.px[static_cast<size_t>(y) * dst.w + x] = pack(r, g, b, a);
    };

    for(int y = 0; y < src.h; y++) {
        for(int x = 0; x < src.w; x++) {
            calc(x, y);
        }
    }
}

LightSource transformLightSource(LightSource light, const IntRect& region, const Transform& ts)
{
    const auto& m = ts.matrix();
    if(light.type == LightSource::Distant)
        return light;
    float sz = std::sqrt(m.a * m.a + m.d * m.d) / 1.41421356f;
    auto p = ts.mapPoint(light.x, light.y);
    light.x = p.x - region.x;
    light.y = p.y - region.y;
    light.z *= sz;
    if(light.type == LightSource::Spot) {
        auto q = ts.mapPoint(light.pointsAtX, light.pointsAtY);
        light.pointsAtX = q.x - region.x;
        light.pointsAtY = q.y - region.y;
        light.pointsAtZ *= sz;
    }

    return light;
}

// --- the filter -----------------------------------------------------------------------

// feImage: elements being drawn by an feImage, against recursion. A list of
// stack frames, so that the thread_local needs no destructor (WASI has no
// __cxa_thread_atexit).
struct FeImageFrame {
    const SVGElement* element;
    const FeImageFrame* parent;
};

thread_local const FeImageFrame* feImageStack = nullptr;

static bool feImageActive(const SVGElement* element)
{
    for(auto frame = feImageStack; frame; frame = frame->parent) {
        if(frame->element == element)
            return true;
    }

    return false;
}

Image renderImage(const FilterPrimitive& fe, const IntRect& region, const IntRect& subregion, const Transform& ts)
{
    auto pix = std::make_shared<Pixmap>(region.w, region.h);
    auto scale = getScale(ts);
    Transform transform(scale.sx, 0, 0, scale.sy, subregion.x, subregion.y);
    auto canvas = Canvas::create(0, 0, region.w, region.h);
    if(fe.imageElement) {
        if(!feImageActive(fe.imageElement)) {
            FeImageFrame frame{fe.imageElement, feImageStack};
            feImageStack = &frame;
            SVGRenderState state(nullptr, nullptr, transform, SVGRenderMode::Painting, canvas);
            fe.imageElement->render(state);
            feImageStack = frame.parent;
        }
    } else if(fe.svg) {
        SVGPreserveAspectRatio aspect(PropertyID::PreserveAspectRatio);
        aspect.parse(fe.preserveAspectRatio);
        SVGRenderState state(nullptr, nullptr, transform, SVGRenderMode::Painting, canvas);
        SVGImageElement::drawSvg(*fe.svg, fe.svgSize, Rect(0, 0, fe.rect.w, fe.rect.h), aspect, state);
    } else if(!fe.image.isNull()) {
        Rect dst(0, 0, fe.rect.w, fe.rect.h);
        Rect src(0, 0, fe.image.width(), fe.image.height());
        SVGPreserveAspectRatio aspect(PropertyID::PreserveAspectRatio);
        aspect.parse(fe.preserveAspectRatio);
        aspect.transformRect(dst, src);
        if(!dst.isEmpty() && !src.isEmpty()) {
            canvas->drawImage(fe.image, dst, src, transform, fe.imageRendering);
        }
    }

    auto surface = canvas->surface();
    auto data = plutovg_surface_get_data(surface);
    auto stride = plutovg_surface_get_stride(surface);
    int w = std::min(region.w, plutovg_surface_get_width(surface));
    int h = std::min(region.h, plutovg_surface_get_height(surface));
    for(int y = 0; y < h; y++)
        std::memcpy(&pix->px[static_cast<size_t>(y) * pix->w], data + static_cast<size_t>(y) * stride, w * 4);
    return fromPixmap(pix, false);
}

Image getInput(const FilterInput& input, const IntRect& region, const PixmapRef& source, const std::vector<Result>& results)
{
    if(input.kind == FilterInput::Reference) {
        for(auto it = results.rbegin(); it != results.rend(); ++it) {
            if(it->name == input.name) {
                return it->image;
            }
        }
    }

    Image image;
    image.region = region;
    image.linear = false;
    if(input.kind == FilterInput::SourceAlpha) {
        auto pix = clonePixmap(*source);
        for(auto& p : pix->px)
            p &= 0xff000000u;
        image.pix = pix;
    } else {
        image.pix = source;
    }

    return image;
}

Image applyPrimitive(const FilterPrimitive& fe, const IntRect& region, const IntRect& subregion, const Transform& ts,
    const PixmapRef& source, const std::vector<Result>& results, bool& invalid)
{
    const bool cs = fe.linearRGB;
    auto input = [&](const FilterInput& in) { return getInput(in, region, source, results); };
    switch(fe.type) {
    case FilterPrimitive::Blend:
    case FilterPrimitive::Composite: {
        auto in1 = intoColorSpace(input(fe.in1), cs);
        auto in2 = intoColorSpace(input(fe.in2), cs);
        auto pix = std::make_shared<Pixmap>(region.w, region.h);
        if(fe.type == FilterPrimitive::Composite && fe.arithmetic) {
            const auto& p1 = in1.pix->px;
            const auto& p2 = in2.pix->px;
            auto calc = [&](uint32_t i1, uint32_t i2, float max) {
                float a = i1 / 255.f, b = i2 / 255.f;
                return bound(0.f, fe.k1 * a * b + fe.k2 * a + fe.k3 * b + fe.k4, max);
            };

            for(size_t i = 0; i < pix->px.size(); i++) {
                uint32_t c1 = p1[i], c2 = p2[i];
                float a = calc(chA(c1), chA(c2), 1.f);
                if(std::fabs(a) <= 4 * 1.1920929e-7f)
                    continue;
                pix->px[i] = pack(toU8(calc(chR(c1), chR(c2), a) * 255.f), toU8(calc(chG(c1), chG(c2), a) * 255.f), toU8(calc(chB(c1), chB(c2), a) * 255.f), toU8(a * 255.f));
            }

            return fromPixmap(pix, cs);
        }

        draw(*pix, *in2.pix, 0, 0, PLUTOVG_OPERATOR_SRC_OVER);
        draw(*pix, *in1.pix, 0, 0, fe.op);
        return fromPixmap(pix, cs);
    }
    case FilterPrimitive::DropShadow: {
        auto in = input(fe.in1);
        auto s = getScale(ts);
        float dx = fe.dx * s.sx, dy = fe.dy * s.sy;
        auto pix = std::make_shared<Pixmap>(in.pix->w, in.pix->h);
        auto inPix = intoColorSpace(in, cs).pix;
        Pixmap shadow(*inPix);
        double sx, sy;
        bool useBox;
        if(resolveStdDev(fe.stdDevX, fe.stdDevY, ts, sx, sy, useBox))
            blur(shadow, sx, sy, useBox);
        uint32_t a8 = static_cast<uint32_t>(std::lround(bound(0.f, fe.opacity, 1.f) * 255.f));
        for(auto& p : shadow.px) {
            float a = a8 / 255.f * (chA(p) / 255.f);
            uint32_t na = toU8(a * 255.f + 0.5f);
            p = pack(toU8(fe.color.red() * a + 0.5f), toU8(fe.color.green() * a + 0.5f), toU8(fe.color.blue() * a + 0.5f), na);
        }

        convertColorSpace(shadow, cs);
        draw(*pix, shadow, static_cast<int>(dx), static_cast<int>(dy), PLUTOVG_OPERATOR_SRC_OVER);
        draw(*pix, *inPix, 0, 0, PLUTOVG_OPERATOR_SRC_OVER);
        return fromPixmap(pix, cs);
    }
    case FilterPrimitive::Flood: {
        auto pix = std::make_shared<Pixmap>(region.w, region.h);
        std::fill(pix->px.begin(), pix->px.end(), premultipliedColor(fe.color, fe.opacity));
        return fromPixmap(pix, false);
    }
    case FilterPrimitive::GaussianBlur: {
        auto in = input(fe.in1);
        double sx, sy;
        bool useBox;
        if(!resolveStdDev(fe.stdDevX, fe.stdDevY, ts, sx, sy, useBox))
            return in;
        auto image = intoColorSpace(in, cs);
        auto pix = take(image);
        blur(*pix, sx, sy, useBox);
        return fromPixmap(pix, cs);
    }
    case FilterPrimitive::Offset: {
        auto in = input(fe.in1);
        auto s = getScale(ts);
        float dx = fe.dx * s.sx, dy = fe.dy * s.sy;
        if(std::fabs(dx) <= 4 * 1.1920929e-7f && std::fabs(dy) <= 4 * 1.1920929e-7f)
            return in;
        auto pix = std::make_shared<Pixmap>(in.pix->w, in.pix->h);
        draw(*pix, *in.pix, static_cast<int>(dx), static_cast<int>(dy), PLUTOVG_OPERATOR_SRC_OVER);
        return fromPixmap(pix, in.linear);
    }
    case FilterPrimitive::Merge: {
        auto pix = std::make_shared<Pixmap>(region.w, region.h);
        for(const auto& in : fe.inputs) {
            auto image = intoColorSpace(input(in), cs);
            draw(*pix, *image.pix, 0, 0, PLUTOVG_OPERATOR_SRC_OVER);
        }

        return fromPixmap(pix, cs);
    }
    case FilterPrimitive::Tile: {
        auto in = input(fe.in1);
        IntRect sub = in.region;
        sub.x -= region.x;
        sub.y -= region.y;
        // tiny-skia's `clone_rect` takes the part inside the image; the
        // pattern still starts at the subregion's origin.
        IntRect clipped;
        if(!fitToRect(sub, { 0, 0, in.pix->w, in.pix->h }, clipped)) {
            invalid = true;
            return in;
        }
        auto pix = std::make_shared<Pixmap>(region.w, region.h);
        for(int y = 0; y < region.h; y++) {
            int ty = ((y - sub.y) % clipped.h + clipped.h) % clipped.h + clipped.y;
            for(int x = 0; x < region.w; x++) {
                int tx = ((x - sub.x) % clipped.w + clipped.w) % clipped.w + clipped.x;
                pix->px[static_cast<size_t>(y) * region.w + x] = in.pix->px[static_cast<size_t>(ty) * in.pix->w + tx];
            }
        }

        return fromPixmap(pix, false);
    }
    case FilterPrimitive::Image:
        return renderImage(fe, region, subregion, ts);
    case FilterPrimitive::ComponentTransfer: {
        auto image = intoColorSpace(input(fe.in1), cs);
        auto pix = take(image);
        demultiplyAlpha(*pix);
        componentTransfer(fe, *pix);
        multiplyAlpha(*pix);
        return fromPixmap(pix, cs);
    }
    case FilterPrimitive::ColorMatrix: {
        auto image = intoColorSpace(input(fe.in1), cs);
        auto pix = take(image);
        demultiplyAlpha(*pix);
        colorMatrix(fe, *pix);
        multiplyAlpha(*pix);
        return fromPixmap(pix, cs);
    }
    case FilterPrimitive::ConvolveMatrix: {
        auto image = intoColorSpace(input(fe.in1), cs);
        auto pix = take(image);
        if(fe.preserveAlpha)
            demultiplyAlpha(*pix);
        convolveMatrix(fe, *pix);
        return fromPixmap(pix, cs);
    }
    case FilterPrimitive::Morphology: {
        auto image = intoColorSpace(input(fe.in1), cs);
        auto pix = take(image);
        auto s = getScale(ts);
        float rx = fe.radiusX * s.sx, ry = fe.radiusY * s.sy;
        if(!(rx > 0.f && ry > 0.f)) {
            std::fill(pix->px.begin(), pix->px.end(), 0u);
            return fromPixmap(pix, cs);
        }

        morphology(fe.op, rx, ry, *pix);
        return fromPixmap(pix, cs);
    }
    case FilterPrimitive::DisplacementMap: {
        auto in1 = intoColorSpace(input(fe.in1), cs);
        auto in2 = intoColorSpace(input(fe.in2), cs);
        auto pix = std::make_shared<Pixmap>(region.w, region.h);
        auto s = getScale(ts);
        displacementMap(fe, fe.scale * s.sx, fe.scale * s.sy, *in1.pix, *in2.pix, *pix);
        return fromPixmap(pix, cs);
    }
    case FilterPrimitive::Turbulence: {
        auto pix = std::make_shared<Pixmap>(region.w, region.h);
        auto s = getScale(ts);
        if(std::fabs(s.sx) <= 4 * 1.1920929e-7f || std::fabs(s.sy) <= 4 * 1.1920929e-7f)
            return fromPixmap(pix, cs);
        const auto& m = ts.matrix();
        turbulence(fe, region.x - m.e, region.y - m.f, s.sx, s.sy, *pix);
        multiplyAlpha(*pix);
        return fromPixmap(pix, cs);
    }
    case FilterPrimitive::DiffuseLighting:
    case FilterPrimitive::SpecularLighting: {
        auto in = input(fe.in1);
        auto pix = std::make_shared<Pixmap>(region.w, region.h);
        auto light = transformLightSource(fe.light, region, ts);
        lighting(fe, light, *in.pix, *pix);
        return fromPixmap(pix, cs);
    }
    }

    return fromPixmap(std::make_shared<Pixmap>(region.w, region.h), cs);
}

// 0: a result, 1: no results, 2: an invalid region.
int applyInner(const Filter& filter, const Transform& transform, const Pixmap& sourceIn, Image& out, IntRect& outRegion)
{
    if(!std::isfinite(filter.rect.x) || !(filter.rect.w > 0.f) || !(filter.rect.h > 0.f))
        return 2;
    IntRect region = toIntRect(filter.rect, transform);
    IntRect sourceRect = { 0, 0, sourceIn.w, sourceIn.h };
    if(!fitToRect(region, sourceRect, region))
        return 2;

    auto source = std::make_shared<Pixmap>(region.w, region.h);
    for(int y = 0; y < region.h; y++)
        std::memcpy(&source->px[static_cast<size_t>(y) * region.w], &sourceIn.px[static_cast<size_t>(y + region.y) * sourceIn.w + region.x], region.w * 4);

    Transform ts = Transform::translated(-region.x, -region.y) * transform;
    IntRect region0 = { 0, 0, region.w, region.h };

    std::vector<Result> results;
    for(const auto& fe : filter.primitives) {
        IntRect subregion = toIntRect(fe.rect, ts);
        if(fe.type == FilterPrimitive::Offset && fe.in1.kind == FilterInput::Reference) {
            for(auto it = results.rbegin(); it != results.rend(); ++it) {
                if(it->name == fe.in1.name) {
                    subregion = it->image.region;
                    break;
                }
            }
        }

        bool invalid = false;
        Image result = applyPrimitive(fe, region0, subregion, ts, source, results, invalid);
        if(invalid)
            return 2;
        if(region0 != subregion) {
            IntRect clip = fe.type == FilterPrimitive::Offset ? region0 : subregion;
            auto pix = take(result);
            for(int y = 0; y < pix->h; y++) {
                for(int x = 0; x < pix->w; x++) {
                    if(x < clip.x || y < clip.y || x >= clip.right() || y >= clip.bottom()) {
                        pix->px[static_cast<size_t>(y) * pix->w + x] = 0;
                    }
                }
            }

            result.region = subregion;
        }

        results.push_back({ fe.result, std::move(result) });
    }

    if(results.empty())
        return 1;
    out = std::move(results.back().image);
    outRegion = region;
    return 0;
}

} // namespace

void applyFilter(const Filter& filter, const Transform& transform, Canvas& canvas)
{
    auto surface = canvas.surface();
    const int w = plutovg_surface_get_width(surface);
    const int h = plutovg_surface_get_height(surface);
    const int stride = plutovg_surface_get_stride(surface);
    auto data = plutovg_surface_get_data(surface);

    Pixmap source(w, h);
    for(int y = 0; y < h; y++)
        std::memcpy(&source.px[static_cast<size_t>(y) * w], data + static_cast<size_t>(y) * stride, w * 4);

    // The canvas transform includes the canvas' own translation.
    Transform ts = Transform::translated(-canvas.x(), -canvas.y()) * transform;
    Pixmap output(w, h);
    Image result;
    IntRect region;
    if(applyInner(filter, ts, source, result, region) == 0) {
        auto image = intoColorSpace(result, false);
        draw(output, *image.pix, region.x, region.y, PLUTOVG_OPERATOR_SRC_OVER);
    }

    for(int y = 0; y < h; y++) {
        std::memcpy(data + static_cast<size_t>(y) * stride, &output.px[static_cast<size_t>(y) * w], w * 4);
    }
}

} // namespace lunasvg
