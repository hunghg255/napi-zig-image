#include "svgrenderstate.h"

#include <cmath>

namespace lunasvg {

SVGBlendInfo::SVGBlendInfo(const SVGElement* element)
    : m_clipper(element->clipper())
    , m_masker(element->masker())
    , m_opacity(element->opacity())
    , m_hasFilter(element->hasFilter())
    , m_blendMode(element->blendMode())
    , m_isolate(element->isolate())
{
}

bool SVGBlendInfo::requiresCompositing(SVGRenderMode mode) const
{
    return (m_clipper && m_clipper->requiresMasking()) || (mode == SVGRenderMode::Painting && (m_masker || m_opacity < 1.f
        || m_hasFilter || m_blendMode != PLUTOVG_OPERATOR_SRC_OVER || m_isolate));
}

// napi-zig-image: a layer for a filtered group, as resvg's `render_group`
// and `render_layer` make it: the filter region (no 2 px margin), at most
// 5x the canvas, rendered without the transform's rotation and skew (the
// layer is drawn with them). False when nothing is drawn.
bool SVGRenderState::beginFilterGroup()
{
    if(!resolveFilters(m_element, m_filters))
        return false;
    if(m_filters.empty())
        return true;

    const auto& m = m_currentTransform.matrix();
    float sx = std::hypot(m.a, m.b);
    float sy = std::hypot(m.c, m.d);
    if(!(sx > 0.f) || !(sy > 0.f))
        return false;
    Transform rest(m.a / sx, m.b / sx, m.c / sy, m.d / sy, 0, 0);
    Transform inverseRest = rest.inverse();
    Transform transform = inverseRest * m_currentTransform;

    auto region = m_filters.front().rect;
    for(const auto& filter : m_filters)
        region.unite(filter.rect);
    auto bbox = transform.mapRect(region);
    if(!std::isfinite(bbox.x) || !std::isfinite(bbox.y) || !std::isfinite(bbox.w) || !std::isfinite(bbox.h))
        return false;

    // resvg's `max_bbox`: the root canvas, extended by twice its size.
    const SVGRenderState* root = this;
    while(root->m_parent)
        root = root->m_parent;
    auto extents = root->m_canvas->extents();
    Rect maxRect(extents.x - 2 * extents.w, extents.y - 2 * extents.h, 5 * extents.w, 5 * extents.h);
    maxRect = inverseRest.mapRect(maxRect);
    float maxL = std::floor(maxRect.x), maxT = std::floor(maxRect.y);
    float maxR = std::ceil(maxRect.right()), maxB = std::ceil(maxRect.bottom());

    double l = std::floor(bbox.x), t = std::floor(bbox.y);
    double r = l + std::max(1.0, static_cast<double>(std::ceil(bbox.w)));
    double b = t + std::max(1.0, static_cast<double>(std::ceil(bbox.h)));
    l = std::max<double>(l, maxL);
    t = std::max<double>(t, maxT);
    r = std::min<double>(r, maxR);
    b = std::min<double>(b, maxB);
    if(r <= l || b <= t)
        return false;

    m_canvas = Canvas::create(static_cast<float>(l), static_cast<float>(t), static_cast<float>(r - l), static_cast<float>(b - t));
    m_currentTransform = transform;
    m_layerTransform = rest;
    return true;
}

const SVGPaintServer* SVGRenderState::contextPaint(uint8_t kind, Rect& bbox, Transform& transform) const
{
    for(auto current = this; current; current = current->m_parent) {
        if(current->m_contextFill || current->m_contextStroke) {
            auto server = kind == 1 ? current->m_contextFill : current->m_contextStroke;
            // A path in a marker painted with the marker's own context.
            if(server && server->contextKind() && current->m_parent)
                return current->m_parent->contextPaint(server->contextKind(), bbox, transform);
            bbox = current->m_contextBoundingBox;
            transform = current->m_contextTransform;
            return server;
        }
    }

    return nullptr;
}

bool SVGRenderState::hasCycleReference(const SVGElement* element) const
{
    auto current = this;
    do {
        if(element == current->element())
            return true;
        current = current->parent();
    } while(current);
    return false;
}

void SVGRenderState::beginGroup(const SVGBlendInfo& blendInfo)
{
    if(m_mode == SVGRenderMode::Painting && blendInfo.hasFilter()) {
        if(!beginFilterGroup()) {
            // Not rendered: draw into a throwaway canvas.
            m_skip = true;
            m_canvas = Canvas::create(0, 0, 1, 1);
            return;
        }

        if(!m_filters.empty())
            return;
    }

    auto requiresCompositing = blendInfo.requiresCompositing(m_mode);
    if(requiresCompositing) {
        auto boundingBox = m_currentTransform.mapRect(m_element->paintBoundingBox());
        boundingBox.intersect(m_canvas->extents());
        m_canvas = Canvas::create(boundingBox);
    } else {
        m_canvas->save();
    }

    if(!requiresCompositing && blendInfo.clipper()) {
        blendInfo.clipper()->applyClipPath(*this);
    }
}

void SVGRenderState::endGroup(const SVGBlendInfo& blendInfo)
{
    if(m_canvas == m_parent->canvas()) {
        m_canvas->restore();
        return;
    }

    if(m_skip)
        return;
    for(const auto& filter : m_filters)
        applyFilter(filter, m_currentTransform, *m_canvas);

    auto opacity = m_mode == SVGRenderMode::Clipping ? 1.f : blendInfo.opacity();
    if(blendInfo.clipper())
        blendInfo.clipper()->applyClipMask(*this);
    if(m_mode == SVGRenderMode::Painting && blendInfo.masker()) {
        blendInfo.masker()->applyMask(*this);
    }

    auto op = m_mode == SVGRenderMode::Painting ? blendInfo.blendMode() : PLUTOVG_OPERATOR_SRC_OVER;
    if(m_filters.empty()) {
        m_parent->m_canvas->blendCanvas(*m_canvas, static_cast<BlendMode>(op), opacity);
    } else {
        m_parent->m_canvas->blendCanvas(*m_canvas, static_cast<BlendMode>(op), opacity, m_layerTransform);
    }
}

} // namespace lunasvg
