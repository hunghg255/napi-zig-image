// SVG text layout (see svg_textlayout.h): usvg 0.49's `text/layout.rs` and
// `text/flatten.rs`, with HarfBuzz in place of harfrust (shaping) and
// skrifa (metrics, outlines), and SheenBidi in place of unicode-bidi.
#include "svg_textlayout.h"

#include <SheenBidi/SheenBidi.h>
#include <hb-ot.h>
#include <hb.h>
#include <plutovg.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <map>
#include <memory>

namespace nzi {

namespace {

constexpr double kPi = 3.14159265358979323846;

// --- geometry -----------------------------------------------------------------------

// tiny-skia's Transform: (x, y) -> (sx x + kx y + tx, ky x + sy y + ty).
struct Transform {
    float sx = 1, ky = 0, kx = 0, sy = 1, tx = 0, ty = 0;

    static Transform translate(float x, float y) { return {1, 0, 0, 1, x, y}; }
    static Transform scale(float x, float y) { return {x, 0, 0, y, 0, 0}; }
    static Transform rotate(float degrees)
    {
        float r = degrees * float(kPi) / 180.f;
        float c = std::cos(r), s = std::sin(r);
        return {c, s, -s, c, 0, 0};
    }

    // self * o: o is applied first.
    Transform preConcat(const Transform& o) const
    {
        Transform t;
        t.sx = sx * o.sx + kx * o.ky;
        t.kx = sx * o.kx + kx * o.sy;
        t.tx = sx * o.tx + kx * o.ty + tx;
        t.ky = ky * o.sx + sy * o.ky;
        t.sy = ky * o.kx + sy * o.sy;
        t.ty = ky * o.tx + sy * o.ty + ty;
        return t;
    }
    Transform postConcat(const Transform& o) const { return o.preConcat(*this); }
    Transform preTranslate(float x, float y) const { return preConcat(translate(x, y)); }
    Transform preScale(float x, float y) const { return preConcat(scale(x, y)); }
    Transform preRotate(float a) const { return preConcat(rotate(a)); }
    Transform preRotateAt(float a, float x, float y) const { return preTranslate(x, y).preRotate(a).preTranslate(-x, -y); }
    void map(float x, float y, float& ox, float& oy) const
    {
        ox = sx * x + kx * y + tx;
        oy = ky * x + sy * y + ty;
    }
    bool isIdentity() const { return sx == 1 && ky == 0 && kx == 0 && sy == 1 && tx == 0 && ty == 0; }
};

struct BBox {
    float left = INFINITY, top = INFINITY, right = -INFINITY, bottom = -INFINITY;
    void add(float x, float y)
    {
        left = std::min(left, x);
        right = std::max(right, x);
        top = std::min(top, y);
        bottom = std::max(bottom, y);
    }
    void add(const BBox& o)
    {
        if(o.empty())
            return;
        add(o.left, o.top);
        add(o.right, o.bottom);
    }
    bool empty() const { return !(left <= right && top <= bottom); }
};

// The bounds of a rectangle under a transform.
BBox mapRect(const Transform& ts, float x, float y, float w, float h)
{
    BBox b;
    float px, py;
    ts.map(x, y, px, py), b.add(px, py);
    ts.map(x + w, y, px, py), b.add(px, py);
    ts.map(x + w, y + h, px, py), b.add(px, py);
    ts.map(x, y + h, px, py), b.add(px, py);
    return b;
}

BBox pathBounds(const plutovg_path_t* path)
{
    BBox b;
    plutovg_path_iterator_t it;
    plutovg_path_iterator_init(&it, path);
    plutovg_point_t pts[3];
    while(plutovg_path_iterator_has_next(&it)) {
        switch(plutovg_path_iterator_next(&it, pts)) {
        case PLUTOVG_PATH_COMMAND_MOVE_TO:
        case PLUTOVG_PATH_COMMAND_LINE_TO:
            b.add(pts[0].x, pts[0].y);
            break;
        case PLUTOVG_PATH_COMMAND_CUBIC_TO:
            for(int i = 0; i < 3; ++i)
                b.add(pts[i].x, pts[i].y);
            break;
        default:
            break;
        }
    }
    return b;
}

void addRectPath(plutovg_path_t* path, const Transform& ts, float x, float y, float w, float h)
{
    float px, py;
    ts.map(x, y, px, py), plutovg_path_move_to(path, px, py);
    ts.map(x + w, y, px, py), plutovg_path_line_to(path, px, py);
    ts.map(x + w, y + h, px, py), plutovg_path_line_to(path, px, py);
    ts.map(x, y + h, px, py), plutovg_path_line_to(path, px, py);
    plutovg_path_close(path);
}

bool pathIsEmpty(const plutovg_path_t* path)
{
    const plutovg_path_element_t* e;
    return plutovg_path_get_elements(path, &e) == 0;
}

// --- cubic arc length (kurbo's `arclen` / `inv_arclen`, to a tolerance) ---------------

struct Cubic {
    double x0, y0, x1, y1, x2, y2, x3, y3;
    void eval(double t, double& x, double& y) const
    {
        double mt = 1 - t;
        double a = mt * mt * mt, b = 3 * mt * mt * t, c = 3 * mt * t * t, d = t * t * t;
        x = a * x0 + b * x1 + c * x2 + d * x3;
        y = a * y0 + b * y1 + c * y2 + d * y3;
    }
    void deriv(double t, double& x, double& y) const
    {
        double mt = 1 - t;
        x = 3 * (mt * mt * (x1 - x0) + 2 * mt * t * (x2 - x1) + t * t * (x3 - x2));
        y = 3 * (mt * mt * (y1 - y0) + 2 * mt * t * (y2 - y1) + t * t * (y3 - y2));
    }
    Cubic subsegment(double t0, double t1) const
    {
        double ax, ay, bx, by, d0x, d0y, d1x, d1y;
        eval(t0, ax, ay);
        eval(t1, bx, by);
        deriv(t0, d0x, d0y);
        deriv(t1, d1x, d1y);
        double s = (t1 - t0) / 3;
        return {ax, ay, ax + d0x * s, ay + d0y * s, bx - d1x * s, by - d1y * s, bx, by};
    }
    double speed(double t) const
    {
        double dx, dy;
        deriv(t, dx, dy);
        return std::sqrt(dx * dx + dy * dy);
    }
    // 8-point Gauss-Legendre over [a, b].
    double gauss(double a, double b) const
    {
        static const double xs[4] = {0.1834346424956498, 0.5255324099163290, 0.7966664774136267, 0.9602898564975363};
        static const double ws[4] = {0.3626837833783620, 0.3137066458778873, 0.2223810344533745, 0.1012285362903763};
        double m = (a + b) / 2, h = (b - a) / 2, sum = 0;
        for(int i = 0; i < 4; ++i)
            sum += ws[i] * (speed(m - h * xs[i]) + speed(m + h * xs[i]));
        return sum * h;
    }
    double arclenRange(double a, double b, double accuracy, int depth = 0) const
    {
        double whole = gauss(a, b);
        double m = (a + b) / 2;
        double halves = gauss(a, m) + gauss(m, b);
        if(std::abs(whole - halves) <= accuracy || depth > 16)
            return halves;
        return arclenRange(a, m, accuracy / 2, depth + 1) + arclenRange(m, b, accuracy / 2, depth + 1);
    }
    double arclen(double accuracy) const { return arclenRange(0, 1, accuracy * 1e-3); }
    double invArclen(double len, double accuracy) const
    {
        if(len <= 0)
            return 0;
        double total = arclen(accuracy);
        if(len >= total)
            return 1;
        double lo = 0, hi = 1;
        for(int i = 0; i < 60 && hi - lo > 1e-9; ++i) {
            double mid = (lo + hi) / 2;
            if(arclenRange(0, mid, accuracy * 1e-3) < len)
                lo = mid;
            else
                hi = mid;
        }
        return (lo + hi) / 2;
    }
};

Cubic curveFromLine(double px, double py, double x, double y)
{
    double x1 = px + (x - px) * 0.33, y1 = py + (y - py) * 0.33;
    double x2 = px + (x - px) * 0.66, y2 = py + (y - py) * 0.66;
    return {px, py, x1, y1, x2, y2, x, y};
}

// The path as cubic segments, as usvg walks it (lines and closes become curves).
std::vector<Cubic> pathCurves(const plutovg_path_t* path)
{
    std::vector<Cubic> out;
    plutovg_path_iterator_t it;
    plutovg_path_iterator_init(&it, path);
    plutovg_point_t pts[3];
    double mx = 0, my = 0, px = 0, py = 0;
    bool first = true;
    while(plutovg_path_iterator_has_next(&it)) {
        switch(plutovg_path_iterator_next(&it, pts)) {
        case PLUTOVG_PATH_COMMAND_MOVE_TO:
            mx = px = pts[0].x;
            my = py = pts[0].y;
            first = false;
            break;
        case PLUTOVG_PATH_COMMAND_LINE_TO:
            if(first)
                break;
            out.push_back(curveFromLine(px, py, pts[0].x, pts[0].y));
            px = pts[0].x, py = pts[0].y;
            break;
        case PLUTOVG_PATH_COMMAND_CUBIC_TO:
            if(first)
                break;
            out.push_back({px, py, pts[0].x, pts[0].y, pts[1].x, pts[1].y, pts[2].x, pts[2].y});
            px = pts[2].x, py = pts[2].y;
            break;
        case PLUTOVG_PATH_COMMAND_CLOSE:
            if(first)
                break;
            out.push_back(curveFromLine(px, py, mx, my));
            px = mx, py = my;
            break;
        }
    }
    return out;
}

// --- Unicode ----------------------------------------------------------------------------

uint32_t decodeUtf8(const std::string& s, size_t i, size_t* len = nullptr)
{
    unsigned char c = s[i];
    uint32_t cp;
    size_t n;
    if(c < 0x80) cp = c, n = 1;
    else if(c < 0xE0) cp = c & 0x1F, n = 2;
    else if(c < 0xF0) cp = c & 0x0F, n = 3;
    else cp = c & 0x07, n = 4;
    for(size_t k = 1; k < n && i + k < s.size(); ++k)
        cp = (cp << 6) | (static_cast<unsigned char>(s[i + k]) & 0x3F);
    if(len)
        *len = n;
    return cp;
}

size_t codePointAt(const std::string& text, size_t byteIdx)
{
    size_t count = 0;
    for(size_t i = 0; i < byteIdx && i < text.size(); ++i)
        if((static_cast<unsigned char>(text[i]) & 0xC0) != 0x80)
            ++count;
    return count;
}

size_t countChars(const std::string& text) { return codePointAt(text, text.size()); }

// unicode-vo: the characters drawn upright in vertical text.
const uint32_t uprightRanges[][2] = {
#include "svg_vo_table.inc"
};

bool isUpright(uint32_t c)
{
    size_t lo = 0, hi = sizeof(uprightRanges) / sizeof(uprightRanges[0]);
    while(lo < hi) {
        size_t mid = (lo + hi) / 2;
        if(c < uprightRanges[mid][0])
            hi = mid;
        else if(c > uprightRanges[mid][1])
            lo = mid + 1;
        else
            return true;
    }
    return false;
}

bool scriptSupportsLetterSpacing(uint32_t c)
{
    switch(hb_unicode_script(hb_unicode_funcs_get_default(), c)) {
    case HB_SCRIPT_ARABIC:
    case HB_SCRIPT_SYRIAC:
    case HB_SCRIPT_NKO:
    case HB_SCRIPT_MANICHAEAN:
    case HB_SCRIPT_PSALTER_PAHLAVI:
    case HB_SCRIPT_MANDAIC:
    case HB_SCRIPT_MONGOLIAN:
    case HB_SCRIPT_PHAGS_PA:
    case HB_SCRIPT_DEVANAGARI:
    case HB_SCRIPT_BENGALI:
    case HB_SCRIPT_GURMUKHI:
    case HB_SCRIPT_MODI:
    case HB_SCRIPT_SHARADA:
    case HB_SCRIPT_SYLOTI_NAGRI:
    case HB_SCRIPT_TIRHUTA:
    case HB_SCRIPT_OGHAM:
        return false;
    default:
        return true;
    }
}

bool isWordSeparator(uint32_t c)
{
    return c == 0x0020 || c == 0x00A0 || c == 0x1361 || c == 0x010100 || c == 0x010101 || c == 0x01039F || c == 0x01091F;
}

// --- fonts --------------------------------------------------------------------------------

struct HbTable {
    hb_blob_t* blob;
    const uint8_t* data;
    unsigned size;
    HbTable(hb_face_t* face, const char tag[4])
    {
        blob = hb_face_reference_table(face, HB_TAG(tag[0], tag[1], tag[2], tag[3]));
        data = reinterpret_cast<const uint8_t*>(hb_blob_get_data(blob, &size));
    }
    ~HbTable() { hb_blob_destroy(blob); }
    bool has(unsigned n) const { return data && size >= n; }
    int16_t i16(unsigned off) const { return int16_t(data[off] << 8 | data[off + 1]); }
    uint16_t u16(unsigned off) const { return uint16_t(data[off] << 8 | data[off + 1]); }
};

// usvg's ResolvedFont: metrics in font units.
struct ResolvedFont {
    size_t id = 0;
    uint16_t unitsPerEm = 1000;
    int16_t ascent = 0, descent = 0;
    uint16_t xHeight = 1;
    int16_t underlinePosition = 0;
    uint16_t underlineThickness = 1;
    int16_t lineThroughPosition = 0;
    int16_t subscriptOffset = 0, superscriptOffset = 0;

    float scale(float fs) const { return fs / unitsPerEm; }
    float ascentAt(float fs) const { return ascent * scale(fs); }
    float descentAt(float fs) const { return descent * scale(fs); }
    float height(float fs) const { return ascentAt(fs) - descentAt(fs); }
    float xHeightAt(float fs) const { return xHeight * scale(fs); }
    float underlinePositionAt(float fs) const { return underlinePosition * scale(fs); }
    float underlineThicknessAt(float fs) const { return underlineThickness * scale(fs); }
    float lineThroughPositionAt(float fs) const { return lineThroughPosition * scale(fs); }
    float subscriptOffsetAt(float fs) const { return subscriptOffset * scale(fs); }
    float superscriptOffsetAt(float fs) const { return superscriptOffset * scale(fs); }

    float alignmentBaselineShift(AlignmentBaseline a, float fs) const
    {
        switch(a) {
        case AlignmentBaseline::BeforeEdge:
        case AlignmentBaseline::TextBeforeEdge: return ascentAt(fs);
        case AlignmentBaseline::Middle: return xHeightAt(fs) * 0.5f;
        case AlignmentBaseline::Central: return ascentAt(fs) - height(fs) * 0.5f;
        case AlignmentBaseline::AfterEdge:
        case AlignmentBaseline::TextAfterEdge:
        case AlignmentBaseline::Ideographic: return descentAt(fs);
        case AlignmentBaseline::Hanging: return ascentAt(fs) * 0.8f;
        case AlignmentBaseline::Mathematical: return ascentAt(fs) * 0.5f;
        default: return 0;
        }
    }
    float dominantBaselineShift(DominantBaseline b, float fs) const
    {
        AlignmentBaseline a = AlignmentBaseline::Auto;
        switch(b) {
        case DominantBaseline::Ideographic: a = AlignmentBaseline::Ideographic; break;
        case DominantBaseline::Alphabetic: a = AlignmentBaseline::Alphabetic; break;
        case DominantBaseline::Hanging: a = AlignmentBaseline::Hanging; break;
        case DominantBaseline::Mathematical: a = AlignmentBaseline::Mathematical; break;
        case DominantBaseline::Central: a = AlignmentBaseline::Central; break;
        case DominantBaseline::Middle: a = AlignmentBaseline::Middle; break;
        case DominantBaseline::TextAfterEdge: a = AlignmentBaseline::TextAfterEdge; break;
        case DominantBaseline::TextBeforeEdge: a = AlignmentBaseline::TextBeforeEdge; break;
        default: break;
        }
        return alignmentBaselineShift(a, fs);
    }
};

using FontRef = std::shared_ptr<const ResolvedFont>;

std::vector<hb_variation_t> toHb(const std::vector<FontVariation>& v)
{
    std::vector<hb_variation_t> out;
    for(const auto& x : v)
        out.push_back({x.tag, x.value});
    return out;
}

bool hasAxis(hb_face_t* face, uint32_t tag)
{
    hb_ot_var_axis_info_t info;
    return hb_ot_var_find_axis_info(face, tag, &info);
}

const uint32_t OPSZ = HB_TAG('o', 'p', 's', 'z');

// A HarfBuzz font of a face at its units per em, with variations.
struct HbFont {
    hb_font_t* font = nullptr;
    HbFont(hb_face_t* face, const std::vector<FontVariation>& variations)
    {
        font = hb_font_create(face);
        if(!variations.empty()) {
            auto v = toHb(variations);
            hb_font_set_variations(font, v.data(), (unsigned)v.size());
        }
    }
    ~HbFont() { hb_font_destroy(font); }
    HbFont(const HbFont&) = delete;
    HbFont& operator=(const HbFont&) = delete;
};

// usvg's `DatabaseExt::load_font` (skrifa's `Metrics`).
FontRef loadFont(FontDB& db, size_t id, const std::vector<FontVariation>& variations)
{
    hb_face_t* face = db.hbFace(id);
    if(!face)
        return nullptr;
    unsigned upem = hb_face_get_upem(face);
    {
        HbTable head(face, "head");
        if(!head.has(54))
            return nullptr;
        upem = head.u16(18);
    }
    if(upem < 16 || upem > 16384)
        return nullptr;
    auto f = std::make_shared<ResolvedFont>();
    f->id = id;
    f->unitsPerEm = (uint16_t)upem;

    HbTable os2(face, "OS/2");
    HbTable hhea(face, "hhea");
    HbTable post(face, "post");
    bool hasOs2 = os2.has(78);
    float ascent = 0, descent = 0;
    bool usedTypo = false;
    if(hasOs2 && (os2.u16(62) & (1 << 7))) {
        ascent = os2.i16(68);
        descent = os2.i16(70);
        usedTypo = true;
    }
    if(!usedTypo) {
        if(hhea.has(36)) {
            ascent = hhea.i16(4);
            descent = hhea.i16(6);
        }
        if(ascent == 0 && descent == 0 && hasOs2) {
            if(os2.i16(68) != 0 || os2.i16(70) != 0) {
                ascent = os2.i16(68);
                descent = os2.i16(70);
            } else {
                ascent = os2.u16(74);
                descent = -float(os2.u16(76));
            }
        }
    }
    float xHeight = -1;
    bool hasXHeight = hasOs2 && os2.u16(0) >= 2 && os2.has(88);
    if(hasXHeight)
        xHeight = os2.i16(86);
    bool hasStrikeout = hasOs2;
    float strikeout = hasOs2 ? os2.i16(28) : 0;
    bool hasUnderline = post.has(12);
    float underlinePos = hasUnderline ? post.i16(8) : 0;
    float underlineThick = hasUnderline ? post.i16(10) : 0;

    std::unique_ptr<HbFont> hbFont;
    if(!variations.empty()) {
        hbFont.reset(new HbFont(face, variations));
        unsigned coords = 0;
        hb_font_get_var_coords_normalized(hbFont->font, &coords);
        if(coords) {
            ascent += hb_ot_metrics_get_variation(hbFont->font, HB_OT_METRICS_TAG_HORIZONTAL_ASCENDER);
            descent += hb_ot_metrics_get_variation(hbFont->font, HB_OT_METRICS_TAG_HORIZONTAL_DESCENDER);
            if(hasXHeight)
                xHeight += hb_ot_metrics_get_variation(hbFont->font, HB_OT_METRICS_TAG_X_HEIGHT);
            if(hasUnderline) {
                underlinePos += hb_ot_metrics_get_variation(hbFont->font, HB_OT_METRICS_TAG_UNDERLINE_OFFSET);
                underlineThick += hb_ot_metrics_get_variation(hbFont->font, HB_OT_METRICS_TAG_UNDERLINE_SIZE);
            }
            if(hasStrikeout)
                strikeout += hb_ot_metrics_get_variation(hbFont->font, HB_OT_METRICS_TAG_STRIKEOUT_OFFSET);
        }
    }
    ascent = std::abs(ascent);
    descent = -std::abs(descent);
    f->ascent = (int16_t)std::lround(ascent);
    f->descent = (int16_t)std::lround(descent);

    long xh = hasXHeight && xHeight > 0 ? std::lround(xHeight) : 0;
    if(xh <= 0 || xh > 65535) {
        // 45% of the height, as Firefox.
        long fb = std::lround((ascent - descent) * 0.45f);
        if(fb <= 0 || fb > 65535)
            return nullptr;
        xh = fb;
    }
    f->xHeight = (uint16_t)xh;
    f->lineThroughPosition = hasStrikeout ? (int16_t)std::lround(strikeout) : int16_t(f->xHeight / 2);
    if(hasUnderline) {
        long t = std::lround(underlineThick);
        f->underlineThickness = t > 0 && t <= 65535 ? (uint16_t)t : uint16_t(upem / 12);
        f->underlinePosition = (int16_t)std::lround(underlinePos);
    } else {
        f->underlinePosition = int16_t(-int(upem) / 9);
        f->underlineThickness = uint16_t(upem / 12);
    }
    // (usvg 0.49 divides where it means to multiply here.)
    f->subscriptOffset = (int16_t)std::lround(upem / 0.2f);
    f->superscriptOffset = (int16_t)std::lround(upem / 0.4f);
    if(hasOs2) {
        f->subscriptOffset = os2.i16(16); // ySubscriptYOffset
        f->superscriptOffset = os2.i16(24); // ySuperscriptYOffset
        if(hbFont) {
            unsigned coords = 0;
            hb_font_get_var_coords_normalized(hbFont->font, &coords);
            if(coords) {
                f->subscriptOffset += (int16_t)std::lround(hb_ot_metrics_get_variation(hbFont->font, HB_OT_METRICS_TAG_SUBSCRIPT_EM_Y_OFFSET));
                f->superscriptOffset += (int16_t)std::lround(hb_ot_metrics_get_variation(hbFont->font, HB_OT_METRICS_TAG_SUPERSCRIPT_EM_Y_OFFSET));
            }
        }
    }
    return f;
}

// --- shaping --------------------------------------------------------------------------------

struct Glyph {
    uint32_t id = 0;
    size_t byteIdx = 0;
    size_t clusterLen = 0;
    int dx = 0, dy = 0, width = 0;
    FontRef font;
    bool isMissing() const { return id == 0; }
};

struct BidiRun {
    size_t start, length;
    bool ltr;
};

// unicode_bidi's `visual_runs` of the first paragraph, with a left-to-right
// paragraph level.
std::vector<BidiRun> bidiRuns(const std::string& text)
{
    std::vector<BidiRun> runs;
    if(text.empty())
        return runs;
    SBCodepointSequence seq = {SBStringEncodingUTF8, (void*)text.data(), text.size()};
    SBAlgorithmRef algo = SBAlgorithmCreate(&seq);
    if(!algo)
        return runs;
    SBParagraphRef para = SBAlgorithmCreateParagraph(algo, 0, text.size(), 0);
    if(para) {
        SBLineRef line = SBParagraphCreateLine(para, 0, SBParagraphGetLength(para));
        if(line) {
            SBUInteger n = SBLineGetRunCount(line);
            const SBRun* r = SBLineGetRunsPtr(line);
            for(SBUInteger i = 0; i < n; ++i)
                runs.push_back({(size_t)r[i].offset, (size_t)r[i].length, (r[i].level & 1) == 0});
            SBLineRelease(line);
        }
        SBParagraphRelease(para);
    }
    SBAlgorithmRelease(algo);
    return runs;
}

hb_script_t guessScript(const char* text, size_t len)
{
    hb_unicode_funcs_t* uf = hb_unicode_funcs_get_default();
    std::string s(text, len);
    for(size_t i = 0; i < s.size();) {
        size_t n;
        uint32_t c = decodeUtf8(s, i, &n);
        i += n;
        hb_script_t sc = hb_unicode_script(uf, c);
        if(sc != HB_SCRIPT_COMMON && sc != HB_SCRIPT_INHERITED && sc != HB_SCRIPT_UNKNOWN)
            return sc;
    }
    return HB_SCRIPT_INVALID;
}

struct ShapeOptions {
    bool smallCaps;
    bool applyKerning;
    const std::vector<FontVariation>* variations;
    float fontSize;
    bool opticalSizingAuto;
};

std::vector<Glyph> shapeTextWithFont(FontDB& db, const std::string& text, const FontRef& font, const ShapeOptions& o)
{
    std::vector<Glyph> glyphs;
    hb_face_t* face = db.hbFace(font->id);
    if(!face)
        return glyphs;
    std::vector<FontVariation> variations = *o.variations;
    if(o.opticalSizingAuto) {
        bool explicitOpsz = false;
        for(const auto& v : variations)
            explicitOpsz |= v.tag == OPSZ;
        if(!explicitOpsz && hasAxis(face, OPSZ))
            variations.push_back({OPSZ, o.fontSize});
    }
    HbFont hb(face, variations);
    std::vector<hb_feature_t> features;
    if(o.smallCaps)
        features.push_back({HB_TAG('s', 'm', 'c', 'p'), 1, HB_FEATURE_GLOBAL_START, HB_FEATURE_GLOBAL_END});
    if(!o.applyKerning)
        features.push_back({HB_TAG('k', 'e', 'r', 'n'), 0, HB_FEATURE_GLOBAL_START, HB_FEATURE_GLOBAL_END});

    hb_buffer_t* buf = hb_buffer_create();
    for(const auto& run : bidiRuns(text)) {
        if(run.length == 0)
            continue;
        const char* sub = text.data() + run.start;
        hb_buffer_clear_contents(buf);
        hb_buffer_add_utf8(buf, sub, (int)run.length, 0, (int)run.length);
        hb_buffer_set_direction(buf, run.ltr ? HB_DIRECTION_LTR : HB_DIRECTION_RTL);
        hb_buffer_set_script(buf, guessScript(sub, run.length));
        hb_shape(hb.font, buf, features.data(), (unsigned)features.size());
        unsigned n = 0;
        hb_glyph_info_t* infos = hb_buffer_get_glyph_infos(buf, &n);
        hb_glyph_position_t* pos = hb_buffer_get_glyph_positions(buf, nullptr);
        for(unsigned i = 0; i < n; ++i) {
            size_t start = infos[i].cluster;
            size_t end = run.length;
            if(run.ltr) {
                if(i + 1 < n)
                    end = infos[i + 1].cluster;
            } else if(i > 0) {
                end = infos[i - 1].cluster;
            }
            Glyph g;
            g.byteIdx = run.start + start;
            g.clusterLen = end >= start ? end - start : 0;
            g.id = infos[i].codepoint;
            g.dx = pos[i].x_offset;
            g.dy = pos[i].y_offset;
            g.width = pos[i].x_advance;
            g.font = font;
            glyphs.push_back(std::move(g));
        }
    }
    hb_buffer_destroy(buf);
    return glyphs;
}

// usvg's default `select_fallback`.
int selectFallback(FontDB& db, uint32_t c, const std::vector<size_t>& exclude)
{
    const FaceInfo& base = db.face(exclude[0]);
    for(size_t id = 0; id < db.size(); ++id) {
        if(std::find(exclude.begin(), exclude.end(), id) != exclude.end())
            continue;
        const FaceInfo& f = db.face(id);
        if(base.style != f.style && base.weight != f.weight && base.stretch != f.stretch)
            continue;
        if(!db.hasChar(id, c))
            continue;
        return (int)id;
    }
    return -1;
}

std::vector<Glyph> shapeText(FontDB& db, const std::string& text, const FontRef& font, const ShapeOptions& o)
{
    std::vector<Glyph> glyphs = shapeTextWithFont(db, text, font, o);
    std::vector<size_t> used = {font->id};
    while(true) {
        const Glyph* missing = nullptr;
        for(const auto& g : glyphs)
            if(g.isMissing()) {
                missing = &g;
                break;
            }
        if(!missing)
            break;
        uint32_t c = decodeUtf8(text, missing->byteIdx);
        int id = selectFallback(db, c, used);
        if(id < 0)
            break;
        FontRef fallback = loadFont(db, (size_t)id, *o.variations);
        if(!fallback)
            break;
        std::vector<Glyph> fb = shapeTextWithFont(db, text, fallback, o);
        bool allMatched = true;
        for(const auto& g : fb)
            allMatched &= !g.isMissing();
        if(allMatched) {
            glyphs = std::move(fb);
            break;
        }
        if(glyphs.size() != fb.size())
            break;
        for(size_t i = 0; i < glyphs.size(); ++i)
            if(glyphs[i].isMissing() && !fb[i].isMissing())
                glyphs[i] = fb[i];
        used.push_back(fallback->id);
    }
    return glyphs;
}

// --- clusters -------------------------------------------------------------------------------

struct PositionedGlyph {
    Transform glyphTs, clusterTs, spanTs;
    uint16_t unitsPerEm;
    float fontSize;
    uint32_t id;
    size_t font;

    Transform transform() const
    {
        float s = fontSize / unitsPerEm;
        return spanTs.preConcat(clusterTs).preConcat(Transform::scale(s, s)).preConcat(glyphTs);
    }
    Transform outlineTransform() const { return transform().preConcat(Transform::scale(1, -1)); }
};

struct GlyphCluster {
    size_t byteIdx = 0;
    uint32_t codepoint = 0;
    float width = 0, advance = 0, textLengthSpacing = 0, ascent = 0, descent = 0;
    bool hasRelativeShift = false;
    std::vector<PositionedGlyph> glyphs;
    Transform ts, pathTs;
    bool visible = true;

    float height() const { return ascent - descent; }
    Transform transform() const { return pathTs.postConcat(ts); }
};

struct FontsCache {
    std::vector<std::pair<FontSpec, FontRef>> entries;
    FontRef get(const FontSpec& f) const
    {
        for(const auto& e : entries)
            if(e.first == f)
                return e.second;
        return nullptr;
    }
};

bool spanContains(const TextSpan& s, size_t byteIdx) { return byteIdx >= s.start && byteIdx < s.end; }

const TextSpan* chunkSpanAt(const TextChunk& chunk, size_t byteIdx)
{
    for(const auto& s : chunk.spans)
        if(spanContains(s, byteIdx))
            return &s;
    return nullptr;
}

GlyphCluster formGlyphCluster(const Glyph* glyphs, size_t count, const std::string& text, float fontSize)
{
    GlyphCluster c;
    float x = 0;
    for(size_t i = 0; i < count; ++i) {
        const Glyph& g = glyphs[i];
        float sx = g.font->scale(fontSize);
        PositionedGlyph pg;
        pg.glyphTs = Transform::translate(x + float(g.dx), -float(g.dy));
        pg.unitsPerEm = g.font->unitsPerEm;
        pg.fontSize = fontSize;
        pg.id = g.id;
        pg.font = g.font->id;
        c.glyphs.push_back(pg);
        x += float(g.width);
        float gw = float(g.width) * sx;
        c.advance += gw;
        if(gw > c.width)
            c.width = gw;
    }
    c.byteIdx = glyphs[0].byteIdx;
    c.codepoint = decodeUtf8(text, c.byteIdx);
    c.ascent = glyphs[0].font->ascentAt(fontSize);
    c.descent = glyphs[0].font->descentAt(fontSize);
    return c;
}

std::vector<GlyphCluster> processChunk(FontDB& db, const TextChunk& chunk, const FontsCache& fonts)
{
    std::vector<Glyph> glyphs;
    std::vector<size_t> positions;
    for(const auto& span : chunk.spans) {
        FontRef font = fonts.get(span.font);
        if(!font)
            continue;
        ShapeOptions o{span.smallCaps, span.applyKerning, &span.font.variations, span.fontSize, span.opticalSizingAuto};
        std::vector<Glyph> tmp = shapeText(db, chunk.text, font, o);
        if(glyphs.empty()) {
            glyphs = std::move(tmp);
            continue;
        }
        positions.clear();
        for(size_t t = 0; t < tmp.size(); ++t) {
            Glyph& ng = tmp[t];
            if(!spanContains(span, ng.byteIdx))
                continue;
            size_t idx = SIZE_MAX;
            for(size_t k = 0; k < glyphs.size(); ++k)
                if(glyphs[k].byteIdx == ng.byteIdx) {
                    idx = k;
                    break;
                }
            if(idx == SIZE_MAX || std::find(positions.begin(), positions.end(), idx) != positions.end())
                continue;
            positions.push_back(idx);
            size_t prevLen = glyphs[idx].clusterLen;
            if(prevLen < ng.clusterLen) {
                for(size_t k = 1; k < ng.clusterLen && idx + 1 < glyphs.size(); ++k)
                    glyphs.erase(glyphs.begin() + idx + 1);
            } else if(prevLen > ng.clusterLen) {
                for(size_t j = 1; j < prevLen; ++j) {
                    if(t + 1 < tmp.size()) {
                        ++t;
                        glyphs.insert(glyphs.begin() + std::min(idx + j, glyphs.size()), tmp[t]);
                    }
                }
            }
            glyphs[idx] = ng;
        }
    }

    std::vector<GlyphCluster> clusters;
    size_t i = 0;
    while(i < glyphs.size()) {
        size_t start = i;
        size_t cluster = glyphs[i].byteIdx;
        while(i < glyphs.size() && glyphs[i].byteIdx == cluster)
            ++i;
        if(const TextSpan* span = chunkSpanAt(chunk, cluster))
            clusters.push_back(formGlyphCluster(&glyphs[start], i - start, chunk.text, span->fontSize));
    }
    return clusters;
}

void applyWritingMode(bool vertical, std::vector<GlyphCluster>& clusters)
{
    if(!vertical)
        return;
    for(auto& c : clusters) {
        if(isUpright(c.codepoint)) {
            Transform ts;
            ts = ts.preTranslate(0, (c.ascent + c.descent) / 2);
            ts = ts.preRotateAt(-90, c.width / 2, -(c.ascent + c.descent) / 2);
            c.pathTs = ts;
            c.ascent = c.width / 2;
            c.descent = -c.width / 2;
        } else {
            c.ts = c.ts.preTranslate(0, (c.ascent + c.descent) / 2);
        }
    }
}

bool approxZero(float v) { return std::abs(v) <= 4 * std::numeric_limits<float>::epsilon() * std::max(1.f, std::abs(v)) || v == 0; }

void applyLetterSpacing(const TextChunk& chunk, std::vector<GlyphCluster>& clusters)
{
    bool any = false;
    for(const auto& s : chunk.spans)
        any |= !approxZero(s.letterSpacing);
    if(!any)
        return;
    size_t n = clusters.size();
    for(size_t i = 0; i < n; ++i) {
        auto& c = clusters[i];
        if(!scriptSupportsLetterSpacing(c.codepoint))
            continue;
        const TextSpan* span = chunkSpanAt(chunk, c.byteIdx);
        if(!span)
            continue;
        if(i != n - 1)
            c.advance += span->letterSpacing;
        if(!(c.advance > 0 && std::isfinite(c.advance))) {
            c.width = 0;
            c.advance = 0;
            c.glyphs.clear();
        }
    }
}

void applyWordSpacing(const TextChunk& chunk, std::vector<GlyphCluster>& clusters)
{
    bool any = false;
    for(const auto& s : chunk.spans)
        any |= !approxZero(s.wordSpacing);
    if(!any)
        return;
    for(auto& c : clusters) {
        if(!isWordSeparator(c.codepoint))
            continue;
        if(const TextSpan* span = chunkSpanAt(chunk, c.byteIdx))
            c.advance += span->wordSpacing;
    }
}

void applyLengthAdjust(const TextChunk& chunk, std::vector<GlyphCluster>& clusters)
{
    bool horizontal = chunk.textPath < 0;
    for(const auto& span : chunk.spans) {
        if(!span.textLength)
            continue;
        float target = *span.textLength;
        std::vector<size_t> idx;
        for(size_t b = span.start; b < span.end; ++b)
            for(size_t k = 0; k < clusters.size(); ++k)
                if(clusters[k].byteIdx == b) {
                    idx.push_back(k);
                    break;
                }
        std::sort(idx.begin(), idx.end());
        idx.erase(std::unique(idx.begin(), idx.end()), idx.end());
        if(idx.empty())
            continue;
        float width = 0;
        for(size_t k : idx)
            width += clusters[k].width;
        if(span.lengthAdjust == LengthAdjust::Spacing) {
            float factor = idx.size() > 1 ? (target - width) / float(idx.size() - 1) : 0;
            for(size_t k : idx) {
                clusters[k].advance = clusters[k].width + factor;
                clusters[k].textLengthSpacing = factor;
            }
        } else {
            float factor = target / width;
            if(factor < 0.001f)
                continue;
            for(size_t k : idx) {
                clusters[k].ts = clusters[k].ts.preScale(factor, 1);
                if(!horizontal) {
                    clusters[k].advance *= factor;
                    clusters[k].width *= factor;
                }
            }
        }
    }
}

float processAnchor(TextAnchor a, float width)
{
    switch(a) {
    case TextAnchor::Middle: return -width / 2;
    case TextAnchor::End: return -width;
    default: return 0;
    }
}

void relativeShifts(const TextInput& text, const TextChunk& chunk, size_t offset, const std::vector<GlyphCluster>& clusters,
    std::vector<std::pair<float, float>>& shifts, std::vector<size_t>& order)
{
    order.resize(clusters.size());
    for(size_t i = 0; i < clusters.size(); ++i)
        order[i] = i;
    std::stable_sort(order.begin(), order.end(), [&](size_t a, size_t b) { return clusters[a].byteIdx < clusters[b].byteIdx; });
    shifts.assign(clusters.size(), {0.f, 0.f});
    float sx = 0, sy = 0;
    for(size_t i : order) {
        size_t cp = offset + codePointAt(chunk.text, clusters[i].byteIdx);
        sx += cp < text.dx.size() ? text.dx[cp] : 0;
        sy += cp < text.dy.size() ? text.dy[cp] : 0;
        shifts[i] = {sx, sy};
    }
}

std::pair<float, float> positionsHorizontal(const TextInput& text, const TextChunk& chunk, size_t offset, std::vector<GlyphCluster>& clusters)
{
    std::vector<std::pair<float, float>> shifts;
    std::vector<size_t> order;
    relativeShifts(text, chunk, offset, clusters, shifts, order);
    size_t first = order.front(), last = order.back();
    if(text.vertical)
        for(auto& s : shifts)
            s = {s.second, -s.first};
    for(size_t i = 1; i < clusters.size(); ++i)
        if(shifts[i] != shifts[i - 1])
            clusters[i].hasRelativeShift = true;

    float left = INFINITY, right = -INFINITY, advance = 0;
    for(size_t i = 0; i < clusters.size(); ++i) {
        float start = advance + shifts[i].first;
        float end = start + clusters[i].advance - clusters[i].textLengthSpacing;
        left = std::min(std::min(left, start), end);
        right = std::max(std::max(right, start), end);
        advance += clusters[i].advance;
    }
    float x = shifts[first].first - left + processAnchor(chunk.anchor, right - left);
    for(size_t i = 0; i < clusters.size(); ++i) {
        auto& c = clusters[i];
        size_t cp = offset + codePointAt(chunk.text, c.byteIdx);
        c.ts = c.ts.preTranslate(x + shifts[i].first, shifts[i].second);
        if(cp < text.rotate.size() && !approxZero(text.rotate[cp])) {
            c.ts = c.ts.preRotate(text.rotate[cp]);
            c.hasRelativeShift = true;
        }
        x += c.advance;
    }
    return {x + shifts[last].first, shifts[last].second};
}

float resolveBaselineShift(const std::vector<BaselineShift>& shifts, const ResolvedFont& font, float fs)
{
    float shift = 0;
    for(auto it = shifts.rbegin(); it != shifts.rend(); ++it) {
        switch(it->kind) {
        case BaselineShift::Subscript: shift -= font.subscriptOffsetAt(fs); break;
        case BaselineShift::Superscript: shift += font.superscriptOffsetAt(fs); break;
        case BaselineShift::Number: shift += it->value; break;
        default: break;
        }
    }
    return shift;
}

float resolveBaseline(const TextSpan& span, const ResolvedFont& font, bool vertical)
{
    float shift = -resolveBaselineShift(span.baselineShift, font, span.fontSize);
    if(!vertical) {
        if(span.alignmentBaseline == AlignmentBaseline::Auto || span.alignmentBaseline == AlignmentBaseline::Baseline)
            shift += font.dominantBaselineShift(span.dominantBaseline, span.fontSize);
        else
            shift += font.alignmentBaselineShift(span.alignmentBaseline, span.fontSize);
    }
    return shift;
}

struct Normal {
    bool valid = false;
    float x = 0, y = 0, angle = 0;
};

std::vector<Normal> collectNormals(const TextInput& text, const std::vector<GlyphCluster>& clusters,
    const std::vector<std::pair<float, float>>& shifts, const plutovg_path_t* path, float offset)
{
    std::vector<double> offsets;
    std::vector<Normal> normals;
    float advance = offset;
    for(size_t i = 0; i < clusters.size(); ++i) {
        float half = clusters[i].width / 2;
        float o = advance + shifts[i].first + half;
        if(o < 0)
            normals.push_back(Normal());
        offsets.push_back(o);
        advance += clusters[i].advance;
    }
    double accuracy = 0.5 / std::max(1.0, (double)text.absScale);
    double length = 0;
    for(const Cubic& curve : pathCurves(path)) {
        double len = curve.arclen(accuracy);
        for(size_t k = normals.size(); k < offsets.size(); ++k) {
            double o = offsets[k];
            if(o >= length && o <= length + len) {
                double t = curve.invArclen(o - length, accuracy);
                t = std::min(1.0, std::max(0.0, t));
                double px, py, dx, dy;
                curve.eval(t, px, py);
                curve.deriv(t, dx, dy);
                double angle = std::atan2(dx, -dy) * 180 / kPi - 90;
                Normal n;
                n.valid = true;
                n.x = (float)px;
                n.y = (float)py;
                n.angle = (float)angle;
                normals.push_back(n);
                if(normals.size() == offsets.size())
                    break;
            }
        }
        length += len;
    }
    while(normals.size() < offsets.size())
        normals.push_back(Normal());
    return normals;
}

std::pair<float, float> positionsPath(const TextInput& text, const TextChunk& chunk, size_t offset, const FontsCache& fonts,
    std::vector<GlyphCluster>& clusters)
{
    float lastX = 0, lastY = 0;
    std::vector<std::pair<float, float>> shifts;
    std::vector<size_t> order;
    relativeShifts(text, chunk, offset, clusters, shifts, order);
    float chunkOffset = text.vertical ? chunk.y.value_or(0) : chunk.x.value_or(0);
    float length = 0;
    for(const auto& c : clusters)
        length += c.advance;
    float start = chunkOffset + chunk.startOffset + processAnchor(chunk.anchor, length);
    const plutovg_path_t* path = text.paths[chunk.textPath];
    auto normals = collectNormals(text, clusters, shifts, path, start);
    for(size_t i = 0; i < clusters.size(); ++i) {
        auto& c = clusters[i];
        const Normal& n = normals[i];
        float dy = shifts[i].second;
        if(!n.valid) {
            c.visible = false;
            continue;
        }
        c.hasRelativeShift = true;
        Transform orig = c.ts;
        float half = c.width / 2;
        c.ts = Transform().preTranslate(n.x - half, n.y).preRotateAt(n.angle, half, 0);
        size_t cp = offset + codePointAt(chunk.text, c.byteIdx);
        float baselineShift = 0;
        if(const TextSpan* span = chunkSpanAt(chunk, c.byteIdx))
            if(FontRef f = fonts.get(span->font))
                baselineShift = -resolveBaseline(*span, *f, text.vertical);
        if(!approxZero(dy) || !approxZero(baselineShift))
            c.ts = c.ts.preTranslate(0, dy - baselineShift);
        if(cp < text.rotate.size() && !approxZero(text.rotate[cp]))
            c.ts = c.ts.preRotate(text.rotate[cp]);
        c.ts = c.ts.preConcat(orig);
        lastX = n.x + c.advance;
        lastY = n.y;
    }
    return {lastX, lastY};
}

struct DecorationSpan {
    float width;
    Transform ts;
};

std::vector<DecorationSpan> collectDecorationSpans(const TextSpan& span, const std::vector<GlyphCluster>& clusters)
{
    std::vector<DecorationSpan> out;
    bool started = false;
    float width = 0;
    Transform ts;
    for(const auto& c : clusters) {
        if(spanContains(span, c.byteIdx)) {
            if(started && c.hasRelativeShift) {
                started = false;
                out.push_back({width, ts});
            }
            if(!started) {
                width = c.advance;
                started = true;
                ts = c.ts;
            } else {
                width += c.advance;
            }
        } else if(started) {
            out.push_back({width, ts});
            started = false;
        }
    }
    if(started)
        out.push_back({width, ts});
    return out;
}

plutovg_path_t* convertDecoration(float dy, const TextSpan& span, const ResolvedFont& font, const std::vector<DecorationSpan>& spans, const Transform& ts)
{
    float thickness = font.underlineThicknessAt(span.fontSize);
    plutovg_path_t* path = plutovg_path_create();
    for(const auto& d : spans) {
        if(!(d.width > 0 && thickness > 0))
            continue;
        addRectPath(path, ts.preConcat(d.ts.preTranslate(0, dy)), 0, -thickness / 2, d.width, thickness);
    }
    if(pathIsEmpty(path)) {
        plutovg_path_destroy(path);
        return nullptr;
    }
    return path;
}

// --- outlines -----------------------------------------------------------------------------

struct Pen {
    plutovg_path_t* path;
    Transform ts;
    void move(float x, float y)
    {
        float px, py;
        ts.map(x, y, px, py);
        plutovg_path_move_to(path, px, py);
    }
};

void penMove(hb_draw_funcs_t*, void* d, hb_draw_state_t*, float x, float y, void*) { static_cast<Pen*>(d)->move(x, y); }
void penLine(hb_draw_funcs_t*, void* d, hb_draw_state_t*, float x, float y, void*)
{
    auto* p = static_cast<Pen*>(d);
    float px, py;
    p->ts.map(x, y, px, py);
    plutovg_path_line_to(p->path, px, py);
}
void penQuad(hb_draw_funcs_t*, void* d, hb_draw_state_t*, float cx, float cy, float x, float y, void*)
{
    auto* p = static_cast<Pen*>(d);
    float a, b, px, py;
    p->ts.map(cx, cy, a, b);
    p->ts.map(x, y, px, py);
    plutovg_path_quad_to(p->path, a, b, px, py);
}
void penCubic(hb_draw_funcs_t*, void* d, hb_draw_state_t*, float c1x, float c1y, float c2x, float c2y, float x, float y, void*)
{
    auto* p = static_cast<Pen*>(d);
    float a, b, c, e, px, py;
    p->ts.map(c1x, c1y, a, b);
    p->ts.map(c2x, c2y, c, e);
    p->ts.map(x, y, px, py);
    plutovg_path_cubic_to(p->path, a, b, c, e, px, py);
}
void penClose(hb_draw_funcs_t*, void* d, hb_draw_state_t*, void*) { plutovg_path_close(static_cast<Pen*>(d)->path); }

// A glyph's outline as HarfBuzz draws it (font units), recorded once per
// font and glyph of a text element and replayed through each glyph's Pen:
// the same calls with the same values as drawing it again.
struct GlyphOutline {
    std::vector<uint8_t> verbs; // 0 move, 1 line, 2 quad, 3 cubic, 4 close
    std::vector<float> coords;
};

void recMove(hb_draw_funcs_t*, void* d, hb_draw_state_t*, float x, float y, void*)
{
    auto* o = static_cast<GlyphOutline*>(d);
    o->verbs.push_back(0);
    o->coords.insert(o->coords.end(), {x, y});
}
void recLine(hb_draw_funcs_t*, void* d, hb_draw_state_t*, float x, float y, void*)
{
    auto* o = static_cast<GlyphOutline*>(d);
    o->verbs.push_back(1);
    o->coords.insert(o->coords.end(), {x, y});
}
void recQuad(hb_draw_funcs_t*, void* d, hb_draw_state_t*, float cx, float cy, float x, float y, void*)
{
    auto* o = static_cast<GlyphOutline*>(d);
    o->verbs.push_back(2);
    o->coords.insert(o->coords.end(), {cx, cy, x, y});
}
void recCubic(hb_draw_funcs_t*, void* d, hb_draw_state_t*, float c1x, float c1y, float c2x, float c2y, float x, float y, void*)
{
    auto* o = static_cast<GlyphOutline*>(d);
    o->verbs.push_back(3);
    o->coords.insert(o->coords.end(), {c1x, c1y, c2x, c2y, x, y});
}
void recClose(hb_draw_funcs_t*, void* d, hb_draw_state_t*, void*) { static_cast<GlyphOutline*>(d)->verbs.push_back(4); }

hb_draw_funcs_t* recordFuncs()
{
    static hb_draw_funcs_t* funcs = [] {
        hb_draw_funcs_t* f = hb_draw_funcs_create();
        hb_draw_funcs_set_move_to_func(f, recMove, nullptr, nullptr);
        hb_draw_funcs_set_line_to_func(f, recLine, nullptr, nullptr);
        hb_draw_funcs_set_quadratic_to_func(f, recQuad, nullptr, nullptr);
        hb_draw_funcs_set_cubic_to_func(f, recCubic, nullptr, nullptr);
        hb_draw_funcs_set_close_path_func(f, recClose, nullptr, nullptr);
        hb_draw_funcs_make_immutable(f);
        return f;
    }();
    return funcs;
}

void replayOutline(const GlyphOutline& o, Pen& pen)
{
    const float* c = o.coords.data();
    for(uint8_t v : o.verbs) {
        switch(v) {
        case 0: penMove(nullptr, &pen, nullptr, c[0], c[1], nullptr), c += 2; break;
        case 1: penLine(nullptr, &pen, nullptr, c[0], c[1], nullptr), c += 2; break;
        case 2: penQuad(nullptr, &pen, nullptr, c[0], c[1], c[2], c[3], nullptr), c += 4; break;
        case 3: penCubic(nullptr, &pen, nullptr, c[0], c[1], c[2], c[3], c[4], c[5], nullptr), c += 6; break;
        default: penClose(nullptr, &pen, nullptr, nullptr); break;
        }
    }
}

struct OutlineFonts {
    FontDB& db;
    std::vector<std::pair<std::pair<size_t, std::vector<FontVariation>>, std::unique_ptr<HbFont>>> fonts;
    hb_font_t* get(size_t id, const std::vector<FontVariation>& v)
    {
        for(auto& e : fonts)
            if(e.first.first == id && e.first.second == v)
                return e.second->font;
        hb_face_t* face = db.hbFace(id);
        if(!face)
            return nullptr;
        fonts.emplace_back(std::make_pair(id, v), std::unique_ptr<HbFont>(new HbFont(face, v)));
        return fonts.back().second->font;
    }
};

struct LayoutSpan {
    const TextSpan* span;
    std::vector<PositionedGlyph> glyphs;
    plutovg_path_t* underline = nullptr;
    plutovg_path_t* overline = nullptr;
    plutovg_path_t* lineThrough = nullptr;
};

} // namespace

void TextOutput::clear()
{
    for(auto& p : paths)
        if(p.path)
            plutovg_path_destroy(p.path);
    paths.clear();
    hasBBox = false;
}

bool layoutText(const TextInput& text, TextOutput& out)
{
    out.clear();
    FontDB& db = FontDB::system();
    FontsCache fonts;
    for(const auto& chunk : text.chunks) {
        for(const auto& span : chunk.spans) {
            if(fonts.get(span.font))
                continue;
            std::vector<FamilyName> families = span.font.families;
            FamilyName serif;
            serif.generic = GenericFamily::Serif;
            families.push_back(serif);
            FontQuery q;
            q.families = &families;
            q.weight = span.font.weight;
            q.stretch = span.font.stretch;
            q.style = span.font.style;
            int id = db.query(q);
            if(id < 0)
                continue;
            if(FontRef f = loadFont(db, (size_t)id, span.font.variations))
                fonts.entries.emplace_back(span.font, f);
        }
    }

    std::vector<LayoutSpan> spans;
    size_t charOffset = 0;
    float lastX = 0, lastY = 0;
    BBox bbox;
    for(const auto& chunk : text.chunks) {
        bool linear = chunk.textPath < 0;
        float x = linear ? chunk.x.value_or(lastX) : 0;
        float y = linear ? chunk.y.value_or(lastY) : 0;
        std::vector<GlyphCluster> clusters = processChunk(db, chunk, fonts);
        if(clusters.empty()) {
            charOffset += countChars(chunk.text);
            continue;
        }
        applyWritingMode(text.vertical, clusters);
        applyLetterSpacing(chunk, clusters);
        applyWordSpacing(chunk, clusters);
        applyLengthAdjust(chunk, clusters);
        auto pos = linear ? positionsHorizontal(text, chunk, charOffset, clusters) : positionsPath(text, chunk, charOffset, fonts, clusters);

        Transform textTs;
        if(text.vertical && linear)
            textTs = textTs.preRotateAt(90, x, y);

        for(const auto& span : chunk.spans) {
            FontRef font = fonts.get(span.font);
            if(!font)
                continue;
            auto decorationSpans = collectDecorationSpans(span, clusters);
            Transform spanTs = textTs.preTranslate(x, y);
            if(linear)
                spanTs = spanTs.preTranslate(0, resolveBaseline(span, *font, text.vertical));

            LayoutSpan ls;
            ls.span = &span;
            float fs = span.fontSize;
            if(span.underlineFill != -2 && !decorationSpans.empty()) {
                float off = text.vertical ? font->height(fs) / 2 : -font->underlinePositionAt(fs);
                if((ls.underline = convertDecoration(off, span, *font, decorationSpans, spanTs)))
                    bbox.add(pathBounds(ls.underline));
            }
            if(span.overlineFill != -2 && !decorationSpans.empty()) {
                float off = text.vertical ? -font->height(fs) / 2 : -font->ascentAt(fs);
                if((ls.overline = convertDecoration(off, span, *font, decorationSpans, spanTs)))
                    bbox.add(pathBounds(ls.overline));
            }
            if(span.lineThroughFill != -2 && !decorationSpans.empty()) {
                float off = text.vertical ? 0 : -font->lineThroughPositionAt(fs);
                if((ls.lineThrough = convertDecoration(off, span, *font, decorationSpans, spanTs)))
                    bbox.add(pathBounds(ls.lineThrough));
            }

            // convert_span: the metrics boxes of every visible cluster.
            BBox spanBox;
            bool anyCluster = false;
            for(const auto& c : clusters) {
                if(!c.visible)
                    continue;
                if(spanContains(span, c.byteIdx)) {
                    for(auto g : c.glyphs) {
                        g.clusterTs = c.transform();
                        g.spanTs = spanTs;
                        ls.glyphs.push_back(g);
                    }
                }
                float advance = c.advance <= 0 ? 1 : c.advance;
                if(!(c.height() > 0))
                    continue;
                BBox r = mapRect(c.transform(), 0, -c.ascent, advance, c.height());
                spanBox.add(mapRect(spanTs, r.left, r.top, r.right - r.left, r.bottom - r.top));
                anyCluster = true;
            }
            if(anyCluster && spanBox.right > spanBox.left && spanBox.bottom > spanBox.top) {
                bbox.add(spanBox);
                spans.push_back(std::move(ls));
            } else {
                for(auto* p : {ls.underline, ls.overline, ls.lineThrough})
                    if(p)
                        plutovg_path_destroy(p);
            }
        }

        charOffset += countChars(chunk.text);
        if(text.vertical && linear)
            std::swap(pos.first, pos.second);
        lastX = x + pos.first;
        lastY = y + pos.second;
    }

    auto freeSpans = [&] {
        for(auto& s : spans)
            for(auto* p : {s.underline, s.overline, s.lineThrough})
                if(p)
                    plutovg_path_destroy(p);
    };
    if(!(bbox.right - bbox.left > 0 && bbox.bottom - bbox.top > 0)) {
        freeSpans();
        return false;
    }

    // flatten
    OutlineFonts outlineFonts{db, {}};
    std::map<std::pair<hb_font_t*, uint32_t>, GlyphOutline> outlines;
    for(auto& s : spans) {
        const TextSpan& span = *s.span;
        auto decoration = [&](plutovg_path_t*& p, int fill, int stroke) {
            if(!p)
                return;
            // Kept without a paint too: it still counts for the bounding box.
            out.paths.push_back({p, fill, stroke, false, span.visible});
            p = nullptr;
        };
        decoration(s.overline, span.overlineFill, span.overlineStroke);
        decoration(s.underline, span.underlineFill, span.underlineStroke);
        plutovg_path_t* path = plutovg_path_create();
        for(const auto& g : s.glyphs) {
            std::vector<FontVariation> v = span.font.variations;
            if(span.opticalSizingAuto) {
                bool explicitOpsz = false;
                for(const auto& x : v)
                    explicitOpsz |= x.tag == OPSZ;
                hb_face_t* face = db.hbFace(g.font);
                if(!explicitOpsz && face && hasAxis(face, OPSZ))
                    v.push_back({OPSZ, g.fontSize});
            }
            hb_font_t* font = outlineFonts.get(g.font, v);
            if(!font)
                continue;
            auto it = outlines.find({font, g.id});
            if(it == outlines.end()) {
                it = outlines.emplace(std::make_pair(font, (uint32_t)g.id), GlyphOutline()).first;
                hb_font_draw_glyph_or_fail(font, g.id, recordFuncs(), &it->second);
            }
            Pen pen{path, g.outlineTransform()};
            replayOutline(it->second, pen);
        }
        if(!pathIsEmpty(path))
            out.paths.push_back({path, span.fill, span.stroke, span.strokeFirst, span.visible});
        else
            plutovg_path_destroy(path);
        decoration(s.lineThrough, span.lineThroughFill, span.lineThroughStroke);
    }
    if(out.paths.empty())
        return false;
    out.bbox = {bbox.left, bbox.top, bbox.right - bbox.left, bbox.bottom - bbox.top};
    out.hasBBox = true;
    return true;
}

float pathLength(const plutovg_path_t* path)
{
    double length = 0;
    for(const auto& c : pathCurves(path))
        length += c.arclen(0.5);
    return (float)length;
}

// svgtypes' `parse_font_families`.
bool parseFontFamilies(const std::string& text, std::vector<FamilyName>& out)
{
    out.clear();
    size_t pos = 0, n = text.size();
    auto isSpace = [](char c) { return c == ' ' || c == '\t' || c == '\n' || c == '\r'; };
    auto skipSpaces = [&] {
        while(pos < n && isSpace(text[pos]))
            ++pos;
    };
    // svgtypes' `parse_ident`: [-]? [a-zA-Z_ non-ASCII] [a-zA-Z0-9_- non-ASCII]*
    auto parseIdent = [&](std::string& id) {
        size_t start = pos;
        auto isStart = [](unsigned char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c >= 0x80; };
        auto isChar = [&](unsigned char c) { return isStart(c) || (c >= '0' && c <= '9') || c == '-'; };
        if(pos < n && text[pos] == '-')
            ++pos;
        if(pos >= n || !isStart(text[pos]))
            return false;
        while(pos < n && isChar(text[pos]))
            ++pos;
        id = text.substr(start, pos - start);
        return true;
    };
    while(pos < n) {
        skipSpaces();
        if(pos >= n)
            return false;
        FamilyName f;
        char ch = text[pos];
        if(ch == '\'' || ch == '"') {
            size_t end = text.find(ch, pos + 1);
            if(end == std::string::npos)
                return false;
            f.name = text.substr(pos + 1, end - pos - 1);
            pos = end + 1;
        } else {
            std::string joined;
            while(pos < n && text[pos] != ',') {
                std::string id;
                if(!parseIdent(id))
                    return false;
                if(!joined.empty())
                    joined += ' ';
                joined += id;
                skipSpaces();
            }
            if(joined == "serif") f.generic = GenericFamily::Serif;
            else if(joined == "sans-serif") f.generic = GenericFamily::SansSerif;
            else if(joined == "cursive") f.generic = GenericFamily::Cursive;
            else if(joined == "fantasy") f.generic = GenericFamily::Fantasy;
            else if(joined == "monospace") f.generic = GenericFamily::Monospace;
            else f.name = joined;
        }
        out.push_back(f);
        if(pos < n) {
            if(text[pos] == ',')
                ++pos;
            else
                break;
        }
    }
    skipSpaces();
    if(pos < n)
        return false;
    out.erase(std::remove_if(out.begin(), out.end(), [](const FamilyName& f) { return f.generic == GenericFamily::None && f.name.empty(); }), out.end());
    return true;
}

} // namespace nzi
