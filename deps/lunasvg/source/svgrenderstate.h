#ifndef LUNASVG_SVGRENDERSTATE_H
#define LUNASVG_SVGRENDERSTATE_H

#include "svgelement.h"
#include "svgfilterelement.h"

#include <vector>

namespace lunasvg {

enum class SVGRenderMode {
    Painting,
    Clipping
};

class SVGBlendInfo {
public:
    explicit SVGBlendInfo(const SVGElement* element);
    SVGBlendInfo(const SVGClipPathElement* clipper, const SVGMaskElement* masker, float opacity)
        : m_clipper(clipper), m_masker(masker), m_opacity(opacity)
    {}

    // napi-zig-image: `filter`, `mix-blend-mode` and `isolation`.
    bool hasFilter() const { return m_hasFilter; }
    int blendMode() const { return m_blendMode; }

    bool requiresCompositing(SVGRenderMode mode) const;
    const SVGClipPathElement* clipper() const { return m_clipper; }
    const SVGMaskElement* masker() const { return m_masker; }
    float opacity() const { return m_opacity; }

private:
    const SVGClipPathElement* m_clipper;
    const SVGMaskElement* m_masker;
    const float m_opacity;
    bool m_hasFilter = false;
    int m_blendMode = PLUTOVG_OPERATOR_SRC_OVER;
    bool m_isolate = false;
};

class SVGRenderState {
public:
    SVGRenderState(const SVGElement* element, const SVGRenderState& parent, const Transform& localTransform)
        : m_element(element), m_parent(&parent), m_currentTransform(parent.currentTransform() * localTransform)
        , m_mode(parent.mode()), m_canvas(parent.canvas())
    {}

    SVGRenderState(const SVGElement* element, const SVGRenderState* parent, const Transform& currentTransform, SVGRenderMode mode, std::shared_ptr<Canvas> canvas)
        : m_element(element), m_parent(parent), m_currentTransform(currentTransform), m_mode(mode), m_canvas(std::move(canvas))
    {}

    Canvas& operator*() const { return *m_canvas; }
    Canvas* operator->() const { return &*m_canvas; }

    const SVGElement* element() const { return m_element; }
    const SVGRenderState* parent() const { return m_parent; }
    const Transform& currentTransform() const { return m_currentTransform; }
    const SVGRenderMode mode() const { return m_mode; }
    const std::shared_ptr<Canvas>& canvas() const { return m_canvas; }

    Rect fillBoundingBox() const { return m_element->fillBoundingBox(); }
    Rect paintBoundingBox() const { return m_element->paintBoundingBox(); }

    bool hasCycleReference(const SVGElement* element) const;

    // napi-zig-image: the paints of the path whose markers are drawn.
    void setContextPaints(const SVGPaintServer* fill, const SVGPaintServer* stroke)
    {
        m_contextFill = fill;
        m_contextStroke = stroke;
        m_contextBoundingBox = m_element->fillBoundingBox();
        m_contextTransform = m_currentTransform;
    }

    const SVGPaintServer* contextPaint(uint8_t kind, Rect& bbox, Transform& transform) const;

    // The coordinates and bounding box a paint server is applied in: the
    // element's, or a context element's.
    void setPaintServerContext(const Rect& bbox, const Transform& transform)
    {
        m_hasPaintServerContext = true;
        m_paintServerBoundingBox = bbox;
        m_paintServerTransform = transform;
    }

    void clearPaintServerContext() { m_hasPaintServerContext = false; }
    Rect paintServerBoundingBox() const { return m_hasPaintServerContext ? m_paintServerBoundingBox : fillBoundingBox(); }
    const Transform& paintServerTransform() const { return m_hasPaintServerContext ? m_paintServerTransform : m_currentTransform; }
    Transform paintServerAdjustment() const { return m_hasPaintServerContext ? m_currentTransform.inverse() * m_paintServerTransform : Transform::Identity; }

    void beginGroup(const SVGBlendInfo& blendInfo);
    void endGroup(const SVGBlendInfo& blendInfo);

private:
    bool beginFilterGroup();

    const SVGElement* m_element;
    const SVGRenderState* m_parent;
    // napi-zig-image: not const, a filtered group's layer has its own
    // (rotation-free) transform.
    Transform m_currentTransform;
    std::vector<Filter> m_filters;
    Transform m_layerTransform;
    bool m_skip = false;
    const SVGPaintServer* m_contextFill = nullptr;
    const SVGPaintServer* m_contextStroke = nullptr;
    Rect m_contextBoundingBox;
    Transform m_contextTransform;
    bool m_hasPaintServerContext = false;
    Rect m_paintServerBoundingBox;
    Transform m_paintServerTransform;
    const SVGRenderMode m_mode;
    std::shared_ptr<Canvas> m_canvas;
};

} // namespace lunasvg

#endif // LUNASVG_SVGRENDERSTATE_H
