// SVG text layout: a port of usvg 0.49's text layout (`text/layout.rs`,
// `text/flatten.rs`): font selection and fallback, bidi reordering, shaping
// with HarfBuzz, letter / word spacing, textLength, text-anchor, baselines,
// decorations, vertical writing and text on a path. The result is one
// outline path per span, in the text element's user space.
#ifndef NZI_SVG_TEXTLAYOUT_H
#define NZI_SVG_TEXTLAYOUT_H

#include "svg_fontdb.h"

#include <optional>
#include <string>
#include <vector>

typedef struct plutovg_path plutovg_path_t;

namespace nzi {

enum class TextAnchor : uint8_t { Start, Middle, End };
enum class AlignmentBaseline : uint8_t { Auto, Baseline, BeforeEdge, TextBeforeEdge, Middle, Central, AfterEdge, TextAfterEdge, Ideographic, Alphabetic, Hanging, Mathematical };
enum class DominantBaseline : uint8_t { Auto, UseScript, NoChange, ResetSize, Ideographic, Alphabetic, Hanging, Mathematical, Central, Middle, TextAfterEdge, TextBeforeEdge };
enum class LengthAdjust : uint8_t { Spacing, SpacingAndGlyphs };

struct FontVariation {
    uint32_t tag;
    float value;
    bool operator==(const FontVariation& o) const { return tag == o.tag && value == o.value; }
};

struct FontSpec {
    std::vector<FamilyName> families;
    FontStyle style = FontStyle::Normal;
    FontStretch stretch = StretchNormal;
    uint16_t weight = 400;
    std::vector<FontVariation> variations;
    bool operator==(const FontSpec& o) const
    {
        return families == o.families && style == o.style && stretch == o.stretch && weight == o.weight && variations == o.variations;
    }
};

struct BaselineShift {
    enum Kind : uint8_t { Baseline, Subscript, Superscript, Number } kind = Baseline;
    float value = 0;
};

// The paints are the caller's: indices it gives here and gets back.
struct TextSpan {
    size_t start = 0, end = 0; // byte range in the chunk's text
    int fill = -1, stroke = -1;
    bool strokeFirst = false; // paint-order: stroke before fill
    FontSpec font;
    float fontSize = 12;
    bool smallCaps = false;
    bool applyKerning = true;
    bool opticalSizingAuto = true;
    // Decorations: -2 none, else the (fill, stroke) paints of the element that declared it.
    int underlineFill = -2, underlineStroke = -2;
    int overlineFill = -2, overlineStroke = -2;
    int lineThroughFill = -2, lineThroughStroke = -2;
    bool visible = true;
    DominantBaseline dominantBaseline = DominantBaseline::Auto;
    AlignmentBaseline alignmentBaseline = AlignmentBaseline::Auto;
    std::vector<BaselineShift> baselineShift;
    float letterSpacing = 0, wordSpacing = 0;
    std::optional<float> textLength;
    LengthAdjust lengthAdjust = LengthAdjust::Spacing;
};

struct TextChunk {
    std::optional<float> x, y;
    TextAnchor anchor = TextAnchor::Start;
    std::vector<TextSpan> spans;
    int textPath = -1; // index into TextInput::paths, or -1 for a linear flow
    float startOffset = 0;
    std::string text;
};

struct TextInput {
    std::vector<float> dx, dy, rotate; // per character (code point)
    bool vertical = false;
    std::vector<TextChunk> chunks;
    std::vector<plutovg_path_t*> paths; // textPath geometry (not owned)
    float absScale = 1;                 // sqrt(sx * sy) of the absolute transform
};

struct Rect {
    float x = 0, y = 0, w = 0, h = 0;
};

struct OutPath {
    plutovg_path_t* path = nullptr; // owned
    int fill = -1, stroke = -1;
    bool strokeFirst = false;
    bool visible = true;
};

struct TextOutput {
    std::vector<OutPath> paths; // in paint order
    Rect bbox;                  // usvg's text bounding box (font metrics)
    bool hasBBox = false;
    TextOutput() = default;
    TextOutput(const TextOutput&) = delete;
    TextOutput& operator=(const TextOutput&) = delete;
    TextOutput(TextOutput&& o) noexcept { swap(o); }
    TextOutput& operator=(TextOutput&& o) noexcept { clear(); swap(o); return *this; }
    ~TextOutput() { clear(); }
    void clear();
    void swap(TextOutput& o)
    {
        paths.swap(o.paths);
        std::swap(bbox, o.bbox);
        std::swap(hasBBox, o.hasBBox);
    }
};

// Returns false when usvg drops the text (nothing to draw, no bounding box).
bool layoutText(const TextInput& input, TextOutput& output);

// The length of a path as usvg measures a `textPath` (for a percentage
// `startOffset`).
float pathLength(const plutovg_path_t* path);

// svgtypes' font family list parser; false on a syntax error.
bool parseFontFamilies(const std::string& text, std::vector<FamilyName>& out);

} // namespace nzi

#endif
