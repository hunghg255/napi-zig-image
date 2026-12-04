#ifndef LUNASVG_SVGFILTERELEMENT_H
#define LUNASVG_SVGFILTERELEMENT_H

// napi-zig-image: SVG filters (`filter`, the `fe*` primitives and the CSS
// filter functions), a port of usvg's filter conversion and resvg's filter
// rendering (resvg 0.49, the version @napi-rs/image uses).

#include "svgelement.h"

#include <vector>

namespace lunasvg {

class SVGRenderState;
class Canvas;

class SVGFilterElement final : public SVGElement {
public:
    SVGFilterElement(Document* document);
};

// Every `fe*` element, including the light sources, `feFuncX` and
// `feMergeNode`. The attributes are read when the filter is resolved; the
// presentation attributes the layout resolves are kept here.
class SVGFilterPrimitiveElement final : public SVGElement {
public:
    SVGFilterPrimitiveElement(Document* document, ElementID id);

    bool colorInterpolationSRGB() const { return m_srgb; }
    const Color& floodColor() const { return m_floodColor; }
    float floodOpacity() const { return m_floodOpacity; }
    const Color& lightingColor() const { return m_lightingColor; }

    void layoutElement(const SVGLayoutState& state) final;

private:
    bool m_srgb = false;
    Color m_floodColor = Color::Black;
    float m_floodOpacity = 1.f;
    Color m_lightingColor = Color::White;
};

struct FilterInput {
    enum Kind : uint8_t { SourceGraphic, SourceAlpha, Reference };
    Kind kind = SourceGraphic;
    std::string name;
};

struct TransferFunction {
    enum Type : uint8_t { Identity, Table, Discrete, Linear, Gamma };
    Type type = Identity;
    std::vector<float> values;
    float slope = 1.f, intercept = 0.f;
    float amplitude = 1.f, exponent = 1.f, offset = 0.f;
};

struct LightSource {
    enum Type : uint8_t { Distant, Point, Spot };
    Type type = Distant;
    float azimuth = 0.f, elevation = 0.f;
    float x = 0.f, y = 0.f, z = 0.f;
    float pointsAtX = 0.f, pointsAtY = 0.f, pointsAtZ = 0.f;
    float specularExponent = 1.f;
    bool hasConeAngle = false;
    float limitingConeAngle = 0.f;
};

struct FilterPrimitive {
    enum Type : uint8_t {
        Blend, ColorMatrix, ComponentTransfer, Composite, ConvolveMatrix, DiffuseLighting, DisplacementMap,
        DropShadow, Flood, GaussianBlur, Image, Merge, Morphology, Offset, SpecularLighting, Tile, Turbulence
    };

    Type type = Flood;
    Rect rect;
    bool linearRGB = true;
    std::string result;

    FilterInput in1;
    FilterInput in2;
    std::vector<FilterInput> inputs; // feMerge

    int op = 0; // blend / composite operator (plutovg), morphology (0 erode, 1 dilate), turbulence (1 fractal noise)
    float k1 = 0.f, k2 = 0.f, k3 = 0.f, k4 = 0.f;
    bool arithmetic = false;

    // feColorMatrix: 0 matrix, 1 saturate, 2 hueRotate, 3 luminanceToAlpha.
    int matrixKind = 0;
    std::vector<float> values;

    TransferFunction funcR, funcG, funcB, funcA;

    // feConvolveMatrix
    int orderX = 3, orderY = 3, targetX = 1, targetY = 1;
    float divisor = 1.f, bias = 0.f;
    int edgeMode = 0; // 0 duplicate, 1 wrap, 2 none
    bool preserveAlpha = false;

    float dx = 0.f, dy = 0.f;
    float stdDevX = 0.f, stdDevY = 0.f;
    Color color = Color::Black; // flood / drop shadow, without alpha
    float opacity = 0.f;

    float scale = 0.f;
    int xChannel = 3, yChannel = 3; // 0 R, 1 G, 2 B, 3 A

    float radiusX = 1.f, radiusY = 1.f;

    float baseFrequencyX = 0.f, baseFrequencyY = 0.f;
    int numOctaves = 1;
    int seed = 0;
    bool stitchTiles = false;

    float surfaceScale = 1.f;
    float lightingConstant = 1.f;
    float specularExponent = 1.f;
    Color lightingColor = Color::White;
    LightSource light;

    // feImage: an element to draw, or an image.
    const SVGElement* imageElement = nullptr;
    Bitmap image;
    std::shared_ptr<Document> svg;
    Size svgSize;
    std::string preserveAspectRatio;
    int imageRendering = 0;
};

struct Filter {
    Rect rect;
    std::vector<FilterPrimitive> primitives;
};

// Resolves the `filter` property of `element`, as usvg does. Returns false
// when the element must not be rendered (a filter that references nothing
// usable); `filters` is then empty.
bool resolveFilters(const SVGElement* element, std::vector<Filter>& filters);

// usvg's `fix_recursive_fe_image`: an element that an `feImage` draws loses
// its `filter` when that names the `feImage`'s own filter. Called once the
// document is laid out.
void fixRecursiveFeImages(SVGElement* root);

// Applies a filter to a layer (premultiplied ARGB, plutovg's format).
// `transform` maps the user space of the filtered element to the layer's
// pixels.
void applyFilter(const Filter& filter, const Transform& transform, Canvas& canvas);

} // namespace lunasvg

#endif // LUNASVG_SVGFILTERELEMENT_H
