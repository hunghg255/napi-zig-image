#ifndef LUNASVG_SVGTEXTELEMENT_H
#define LUNASVG_SVGTEXTELEMENT_H

// napi-zig-image: text is laid out by a port of usvg's text layout
// (src/c/svg_textlayout.cpp: HarfBuzz shaping, fontdb-style font matching)
// instead of lunasvg's own. This file collects the text chunks and spans of
// a `text` element the way usvg's `parser/text.rs` does, and draws the
// outlines the layout returns.

#include "svgelement.h"

#include <string>
#include <utility>
#include <vector>

namespace lunasvg {

class SVGTextContentElement : public SVGGraphicsElement {
public:
    SVGTextContentElement(Document* document, ElementID id);

    bool isTextContentElement() const final { return true; }

    const SVGPaintServer& fill() const { return m_fill; }
    const SVGPaintServer& stroke() const { return m_stroke; }
    const StrokeData& strokeData() const { return m_strokeData; }
    FillRule fill_rule() const { return m_fill_rule; }
    FillRule clip_rule() const { return m_clip_rule; }

    void layoutElement(const SVGLayoutState& state) override;

private:
    SVGPaintServer m_fill;
    SVGPaintServer m_stroke;
    StrokeData m_strokeData;
    FillRule m_fill_rule = FillRule::NonZero;
    FillRule m_clip_rule = FillRule::NonZero;
};

class SVGTextPositioningElement : public SVGTextContentElement {
public:
    SVGTextPositioningElement(Document* document, ElementID id);

    bool isTextPositioningElement() const final { return true; }

    const LengthList& x() const { return m_x.values(); }
    const LengthList& y() const { return m_y.values(); }
    const LengthList& dx() const { return m_dx.values(); }
    const LengthList& dy() const { return m_dy.values(); }
    const NumberList& rotate() const { return m_rotate.values(); }

private:
    SVGLengthList m_x;
    SVGLengthList m_y;
    SVGLengthList m_dx;
    SVGLengthList m_dy;
    SVGNumberList m_rotate;
};

class SVGTSpanElement final : public SVGTextPositioningElement {
public:
    SVGTSpanElement(Document* document);
};

// Its x / y / dx / dy are ignored, as usvg does.
class SVGTextPathElement final : public SVGTextPositioningElement, public SVGURIReference {
public:
    SVGTextPathElement(Document* document);
};

struct SVGTextOutline {
    Path path;
    const SVGTextContentElement* owner = nullptr; // the element whose fill and stroke paint it
    bool strokeFirst = false;
    bool visible = true;
};

class SVGTextElement final : public SVGTextPositioningElement {
public:
    SVGTextElement(Document* document);

    Rect fillBoundingBox() const final { return m_fillBoundingBox; }
    Rect strokeBoundingBox() const final { return m_strokeBoundingBox; }

    void layout(SVGLayoutState& state) final;
    void render(SVGRenderState& state) const final;

private:
    void buildLayout();
    std::vector<SVGTextOutline> m_outlines;
    Rect m_fillBoundingBox = Rect::Empty;
    Rect m_strokeBoundingBox = Rect::Empty;
};

// The CSS `font` shorthand as usvg expands it (svgtypes' FontShorthand);
// false when it does not parse.
bool expandFontShorthand(std::string_view value, std::vector<std::pair<PropertyID, std::string>>& out);

} // namespace lunasvg

#endif // LUNASVG_SVGTEXTELEMENT_H
