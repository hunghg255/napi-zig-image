// napi-zig-image: SVG filters. The conversion follows usvg 0.49
// (crates/usvg/src/parser/filter.rs) and the rendering resvg 0.49
// (crates/resvg/src/filter), including their quirks, since the reference
// these renders are compared with is resvg.

#include "svgfilterelement.h"
#include "svglayoutstate.h"
#include "svgrenderstate.h"
#include "svgparserutils.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>

namespace lunasvg {

SVGFilterElement::SVGFilterElement(Document* document)
    : SVGElement(document, ElementID::Filter)
{
}

SVGFilterPrimitiveElement::SVGFilterPrimitiveElement(Document* document, ElementID id)
    : SVGElement(document, id)
{
}

void SVGFilterPrimitiveElement::layoutElement(const SVGLayoutState& state)
{
    SVGElement::layoutElement(state);
    m_srgb = state.color_interpolation_filters_srgb();
    m_floodColor = state.flood_color();
    m_floodOpacity = state.flood_opacity();
    m_lightingColor = state.lighting_color();
}

// --- attribute parsing (svgtypes) ----------------------------------------------------

static bool parseFloat(std::string_view input, float& value)
{
    stripLeadingAndTrailingSpaces(input);
    float v;
    if(!parseNumber(input, v) || !input.empty())
        return false;
    value = v;
    return true;
}

static float numberAttribute(const SVGElement* element, PropertyID id, float defaultValue)
{
    if(!element->hasAttribute(id))
        return defaultValue;
    float value;
    if(parseFloat(element->getAttribute(id), value))
        return value;
    return defaultValue;
}

static bool hasNumberAttribute(const SVGElement* element, PropertyID id, float& value)
{
    return element->hasAttribute(id) && parseFloat(element->getAttribute(id), value);
}

// A number list; false when an item is invalid.
static bool parseNumberList(std::string_view input, std::vector<float>& values)
{
    values.clear();
    stripLeadingAndTrailingSpaces(input);
    while(!input.empty()) {
        float value;
        if(!parseNumber(input, value))
            return false;
        values.push_back(value);
        skipOptionalSpacesOrComma(input);
    }

    return true;
}

static bool numberListAttribute(const SVGElement* element, PropertyID id, std::vector<float>& values)
{
    if(!element->hasAttribute(id))
        return false;
    return parseNumberList(element->getAttribute(id), values);
}

static std::string_view stringAttribute(const SVGElement* element, PropertyID id)
{
    std::string_view value(element->getAttribute(id));
    stripLeadingAndTrailingSpaces(value);
    return value;
}

static bool approxZero(float v) { return std::fabs(v) <= 4 * 1.1920929e-7f; }

// An optional length converted to user units (usvg's `convert_length`):
// with objectBoundingBox units a percentage is a fraction.
static bool lengthAttribute(const SVGElement* element, PropertyID id, Units units, LengthDirection direction, float& value)
{
    if(!element->hasAttribute(id))
        return false;
    Length length;
    if(!length.parse(element->getAttribute(id), LengthNegativeMode::Allow))
        return false;
    LengthContext context(element, units);
    value = context.valueForLength(length, direction);
    return true;
}

static Units unitsAttribute(const SVGElement* element, PropertyID id, Units defaultValue)
{
    auto value = stringAttribute(element, id);
    if(value == "userSpaceOnUse")
        return Units::UserSpaceOnUse;
    if(value == "objectBoundingBox")
        return Units::ObjectBoundingBox;
    return defaultValue;
}

static bool isNonZeroRect(const Rect& r)
{
    return r.w > 0.f && r.h > 0.f && std::isfinite(r.x) && std::isfinite(r.y) && std::isfinite(r.w) && std::isfinite(r.h);
}

static Rect bboxTransform(const Rect& r, const Rect& bbox)
{
    return Rect(r.x * bbox.w + bbox.x, r.y * bbox.h + bbox.y, r.w * bbox.w, r.h * bbox.h);
}

// --- conversion (usvg) ----------------------------------------------------------------

static const SVGElement* hrefTarget(const SVGElement* element)
{
    std::string_view href(element->getAttribute(PropertyID::Href));
    stripLeadingAndTrailingSpaces(href);
    if(href.empty() || href.front() != '#')
        return nullptr;
    return element->rootElement()->getElementById(href.substr(1));
}

// The `filter` element itself and the ones it links to with `href`.
static std::vector<const SVGElement*> hrefChain(const SVGElement* element)
{
    std::vector<const SVGElement*> chain;
    for(auto current = element; current; current = hrefTarget(current)) {
        if(std::find(chain.begin(), chain.end(), current) != chain.end())
            break;
        chain.push_back(current);
    }

    return chain;
}

// usvg's `resolve_filter_attr`: an attribute missing on the filter comes
// from the first linked filter that has it.
static const SVGElement* resolveFilterAttribute(const std::vector<const SVGElement*>& chain, PropertyID id)
{
    if(chain.front()->hasAttribute(id))
        return chain.front();
    for(auto link : chain) {
        if(link->id() != ElementID::Filter)
            break;
        if(link->hasAttribute(id)) {
            return link;
        }
    }

    return chain.front();
}

static bool isPrimitive(ElementID id)
{
    switch(id) {
    case ElementID::FeBlend:
    case ElementID::FeColorMatrix:
    case ElementID::FeComponentTransfer:
    case ElementID::FeComposite:
    case ElementID::FeConvolveMatrix:
    case ElementID::FeDiffuseLighting:
    case ElementID::FeDisplacementMap:
    case ElementID::FeDropShadow:
    case ElementID::FeFlood:
    case ElementID::FeGaussianBlur:
    case ElementID::FeImage:
    case ElementID::FeMerge:
    case ElementID::FeMorphology:
    case ElementID::FeOffset:
    case ElementID::FeSpecularLighting:
    case ElementID::FeTile:
    case ElementID::FeTurbulence:
        return true;
    default:
        return false;
    }
}

static bool hasElementChildren(const SVGElement* element)
{
    for(const auto& child : element->children()) {
        if(toSVGElement(child))
            return true;
    }

    return false;
}

static FilterInput parseInput(std::string_view value)
{
    FilterInput input;
    if(value == "SourceGraphic" || value == "BackgroundImage" || value == "BackgroundAlpha" || value == "FillPaint" || value == "StrokePaint") {
        input.kind = FilterInput::SourceGraphic;
    } else if(value == "SourceAlpha") {
        input.kind = FilterInput::SourceAlpha;
    } else {
        input.kind = FilterInput::Reference;
        input.name.assign(value);
    }

    return input;
}

static FilterInput resolveInput(const SVGElement* fe, PropertyID id, const std::vector<FilterPrimitive>& primitives)
{
    if(fe->hasAttribute(id)) {
        auto input = parseInput(fe->getAttribute(id));
        if(input.kind == FilterInput::Reference) {
            auto found = std::any_of(primitives.begin(), primitives.end(), [&](const FilterPrimitive& p) { return p.result == input.name; });
            if(!found) {
                FilterInput fallback;
                if(!primitives.empty()) {
                    fallback.kind = FilterInput::Reference;
                    fallback.name = primitives.back().result;
                }

                return fallback;
            }
        }

        return input;
    }

    FilterInput input;
    if(!primitives.empty()) {
        input.kind = FilterInput::Reference;
        input.name = primitives.back().result;
    }

    return input;
}

struct ResultNames {
    std::vector<std::string> names;
    int index = 1;
};

static std::string generateResult(const SVGElement* fe, ResultNames& results)
{
    if(fe->hasAttribute(PropertyID::Result)) {
        const auto& name = fe->getAttribute(PropertyID::Result);
        results.names.push_back(name);
        results.index++;
        return name;
    }

    while(true) {
        auto name = "result" + std::to_string(results.index++);
        if(std::find(results.names.begin(), results.names.end(), name) == results.names.end())
            return name;
    }
}

static void makeDummy(FilterPrimitive& p)
{
    p.type = FilterPrimitive::Flood;
    p.color = Color::Black;
    p.opacity = 0.f;
}

static void splitAlpha(const Color& color, float opacity, FilterPrimitive& p)
{
    p.color = Color(color.red(), color.green(), color.blue(), 255);
    p.opacity = color.alphaF() * opacity;
}

static void convertStdDeviation(const SVGElement* fe, const Size& scale, float defaultValue, FilterPrimitive& p)
{
    float x = defaultValue, y = defaultValue;
    if(fe->hasAttribute(PropertyID::StdDeviation)) {
        // At most two numbers, or `0 0`.
        std::string_view input(fe->getAttribute(PropertyID::StdDeviation));
        std::vector<float> list;
        skipOptionalSpaces(input);
        while(list.size() < 3) {
            float v;
            if(!parseNumber(input, v))
                break;
            list.push_back(v);
            skipOptionalSpacesOrComma(input);
        }

        if(list.size() == 1) {
            x = y = list[0];
        } else if(list.size() == 2) {
            x = list[0];
            y = list[1];
        } else {
            x = y = 0.f;
        }
    }

    x *= scale.w;
    y *= scale.h;
    p.stdDevX = x > 0.f && std::isfinite(x) ? x : 0.f;
    p.stdDevY = y > 0.f && std::isfinite(y) ? y : 0.f;
}

static void convertTransferFunction(const SVGElement* node, TransferFunction& func)
{
    auto type = stringAttribute(node, PropertyID::Type);
    if(!node->hasAttribute(PropertyID::Type))
        return;
    if(type == "identity") {
        func = TransferFunction();
    } else if(type == "table" || type == "discrete") {
        func = TransferFunction();
        func.type = type == "table" ? TransferFunction::Table : TransferFunction::Discrete;
        if(!numberListAttribute(node, PropertyID::TableValues, func.values))
            func.values.clear();
    } else if(type == "linear") {
        func = TransferFunction();
        func.type = TransferFunction::Linear;
        func.slope = numberAttribute(node, PropertyID::Slope, 1.f);
        func.intercept = numberAttribute(node, PropertyID::Intercept, 0.f);
    } else if(type == "gamma") {
        func = TransferFunction();
        func.type = TransferFunction::Gamma;
        func.amplitude = numberAttribute(node, PropertyID::Amplitude, 1.f);
        func.exponent = numberAttribute(node, PropertyID::Exponent, 1.f);
        func.offset = numberAttribute(node, PropertyID::Offset, 0.f);
    }
}

static bool convertLightSource(const SVGElement* fe, LightSource& light)
{
    for(const auto& child : fe->children()) {
        auto node = toSVGElement(child);
        if(node == nullptr)
            continue;
        switch(node->id()) {
        case ElementID::FeDistantLight:
            light = LightSource();
            light.type = LightSource::Distant;
            light.azimuth = numberAttribute(node, PropertyID::Azimuth, 0.f);
            light.elevation = numberAttribute(node, PropertyID::Elevation, 0.f);
            return true;
        case ElementID::FePointLight:
            light = LightSource();
            light.type = LightSource::Point;
            light.x = numberAttribute(node, PropertyID::X, 0.f);
            light.y = numberAttribute(node, PropertyID::Y, 0.f);
            light.z = numberAttribute(node, PropertyID::Z, 0.f);
            return true;
        case ElementID::FeSpotLight: {
            light = LightSource();
            light.type = LightSource::Spot;
            light.x = numberAttribute(node, PropertyID::X, 0.f);
            light.y = numberAttribute(node, PropertyID::Y, 0.f);
            light.z = numberAttribute(node, PropertyID::Z, 0.f);
            light.pointsAtX = numberAttribute(node, PropertyID::PointsAtX, 0.f);
            light.pointsAtY = numberAttribute(node, PropertyID::PointsAtY, 0.f);
            light.pointsAtZ = numberAttribute(node, PropertyID::PointsAtZ, 0.f);
            auto exponent = numberAttribute(node, PropertyID::SpecularExponent, 1.f);
            light.specularExponent = exponent >= 0.f && std::isfinite(exponent) ? exponent : 1.f;
            light.hasConeAngle = hasNumberAttribute(node, PropertyID::LimitingConeAngle, light.limitingConeAngle);
            return true;
        }
        default:
            break;
        }
    }

    return false;
}

static bool convertColorMatrix(const SVGElement* fe, FilterPrimitive& p)
{
    auto type = stringAttribute(fe, PropertyID::Type);
    std::vector<float> list;
    bool hasList = numberListAttribute(fe, PropertyID::Values, list);
    if(fe->hasAttribute(PropertyID::Type) && type == "saturate") {
        if(hasList) {
            p.matrixKind = 1;
            p.values = { list.empty() ? 1.f : std::clamp(list[0], 0.f, 1.f) };
            return true;
        }
    } else if(fe->hasAttribute(PropertyID::Type) && type == "hueRotate") {
        if(hasList) {
            p.matrixKind = 2;
            p.values = { list.empty() ? 0.f : list[0] };
            return true;
        }
    } else if(fe->hasAttribute(PropertyID::Type) && type == "luminanceToAlpha") {
        p.matrixKind = 3;
        return true;
    } else if(hasList && list.size() == 20) {
        p.matrixKind = 0;
        p.values = std::move(list);
        return true;
    }

    return false;
}

static bool convertConvolveMatrix(const SVGElement* fe, FilterPrimitive& p)
{
    int orderX = 3, orderY = 3;
    if(fe->hasAttribute(PropertyID::Order)) {
        std::string_view input(fe->getAttribute(PropertyID::Order));
        skipOptionalSpaces(input);
        float x, y;
        int ix = 3, iy;
        if(parseNumber(input, x)) {
            ix = static_cast<int>(x);
            skipOptionalSpacesOrComma(input);
            iy = parseNumber(input, y) ? static_cast<int>(y) : ix;
        } else {
            iy = ix;
        }

        if(ix > 0 && iy > 0) {
            orderX = ix;
            orderY = iy;
        }
    }

    std::vector<float> matrix;
    std::vector<float> list;
    if(numberListAttribute(fe, PropertyID::KernelMatrix, list) && list.size() == static_cast<size_t>(orderX * orderY))
        matrix = std::move(list);

    float kernelSum = 0.f;
    for(auto v : matrix)
        kernelSum += v;
    kernelSum = std::round(kernelSum * 1000000.f) / 1000000.f;
    if(approxZero(kernelSum))
        kernelSum = 1.f;

    float divisor = numberAttribute(fe, PropertyID::Divisor, kernelSum);
    if(approxZero(divisor))
        return false;

    auto parseTarget = [](const SVGElement* fe, PropertyID id, int order, int& target) {
        float t = std::floor(order / 2.f);
        float value;
        if(hasNumberAttribute(fe, id, value))
            t = value;
        int it = static_cast<int>(t);
        if(it < 0 || it >= order)
            return false;
        target = it;
        return true;
    };

    if(!parseTarget(fe, PropertyID::TargetX, orderX, p.targetX) || !parseTarget(fe, PropertyID::TargetY, orderY, p.targetY))
        return false;
    // usvg's ConvolveMatrixData::new: the matrix must have the order's size.
    if(matrix.size() != static_cast<size_t>(orderX * orderY))
        return false;

    p.orderX = orderX;
    p.orderY = orderY;
    p.values = std::move(matrix);
    p.divisor = divisor;
    p.bias = numberAttribute(fe, PropertyID::Bias, 0.f);
    auto edgeMode = stringAttribute(fe, PropertyID::EdgeMode);
    p.edgeMode = edgeMode == "none" ? 2 : edgeMode == "wrap" ? 1 : 0;
    p.preserveAlpha = stringAttribute(fe, PropertyID::PreserveAlpha) == "true";
    return true;
}

// usvg's `resolve_primitive_region`.
static bool resolvePrimitiveRegion(const SVGElement* fe, Units units, const Rect& bbox, bool hasBBox, const Rect& filterRegion, Rect& result)
{
    float x = 0, y = 0, w = 0, h = 0;
    bool hasX = lengthAttribute(fe, PropertyID::X, units, LengthDirection::Horizontal, x);
    bool hasY = lengthAttribute(fe, PropertyID::Y, units, LengthDirection::Vertical, y);
    bool hasW = lengthAttribute(fe, PropertyID::Width, units, LengthDirection::Horizontal, w);
    bool hasH = lengthAttribute(fe, PropertyID::Height, units, LengthDirection::Vertical, h);

    Rect region = filterRegion;
    if(fe->id() == ElementID::FeFlood || fe->id() == ElementID::FeImage) {
        if(units == Units::ObjectBoundingBox) {
            if(!hasBBox)
                return false;
            Rect r(hasX ? x : 0.f, hasY ? y : 0.f, hasW ? w : 1.f, hasH ? h : 1.f);
            if(!isNonZeroRect(r))
                return false;
            result = bboxTransform(r, bbox);
            return true;
        }
    }

    if(units == Units::ObjectBoundingBox) {
        Rect sub(hasX ? x : 0.f, hasY ? y : 0.f, hasW ? w : 1.f, hasH ? h : 1.f);
        if(!isNonZeroRect(sub))
            return false;
        result = bboxTransform(region, sub);
        return isNonZeroRect(result);
    }

    result = Rect(hasX ? x : region.x, hasY ? y : region.y, hasW ? w : region.w, hasH ? h : region.h);
    return isNonZeroRect(result);
}

static void convertImage(const SVGElement* fe, FilterPrimitive& p)
{
    p.type = FilterPrimitive::Image;
    if(auto target = hrefTarget(fe)) {
        // usvg converts the element as a `use` would (without the
        // transforms of its ancestors).
        p.imageElement = target;
        return;
    }

    const auto& href = fe->getAttribute(PropertyID::Href);
    if(!href.empty()) {
        auto resource = loadImageResourceEx(href);
        p.image = std::move(resource.bitmap);
        p.svg = std::move(resource.svg);
        p.svgSize = resource.svgSize;
    }

    p.imageRendering = fe->imageRendering();
    if(p.image.isNull() && p.svg == nullptr) {
        makeDummy(p);
        return;
    }

    p.preserveAspectRatio = fe->getAttribute(PropertyID::PreserveAspectRatio);
}

static std::vector<FilterPrimitive> collectPrimitives(const SVGElement* filter, Units units, const Rect& bbox, bool hasBBox, const Rect& filterRegion)
{
    std::vector<FilterPrimitive> primitives;
    ResultNames results;
    Size scale(1.f, 1.f);
    if(units == Units::ObjectBoundingBox) {
        if(!hasBBox)
            return primitives;
        scale = bbox.size();
    }

    for(const auto& child : filter->children()) {
        auto fe = toSVGElement(child);
        if(fe == nullptr)
            continue;
        Rect subregion;
        if(!resolvePrimitiveRegion(fe, units, bbox, hasBBox, filterRegion, subregion))
            break;
        if(!isPrimitive(fe->id()))
            continue;

        FilterPrimitive p;
        switch(fe->id()) {
        case ElementID::FeDropShadow: {
            p.type = FilterPrimitive::DropShadow;
            p.in1 = resolveInput(fe, PropertyID::In, primitives);
            convertStdDeviation(fe, scale, 2.f, p);
            auto primitive = static_cast<const SVGFilterPrimitiveElement*>(fe);
            splitAlpha(primitive->floodColor(), primitive->floodOpacity(), p);
            p.dx = numberAttribute(fe, PropertyID::Dx, 2.f) * scale.w;
            p.dy = numberAttribute(fe, PropertyID::Dy, 2.f) * scale.h;
            break;
        }
        case ElementID::FeGaussianBlur:
            p.type = FilterPrimitive::GaussianBlur;
            p.in1 = resolveInput(fe, PropertyID::In, primitives);
            convertStdDeviation(fe, scale, 0.f, p);
            break;
        case ElementID::FeOffset:
            p.type = FilterPrimitive::Offset;
            p.in1 = resolveInput(fe, PropertyID::In, primitives);
            p.dx = numberAttribute(fe, PropertyID::Dx, 0.f) * scale.w;
            p.dy = numberAttribute(fe, PropertyID::Dy, 0.f) * scale.h;
            break;
        case ElementID::FeBlend: {
            p.type = FilterPrimitive::Blend;
            static const struct { std::string_view name; int op; } modes[] = {
                {"normal", PLUTOVG_OPERATOR_SRC_OVER},
                {"multiply", PLUTOVG_OPERATOR_MULTIPLY},
                {"screen", PLUTOVG_OPERATOR_SCREEN},
                {"overlay", PLUTOVG_OPERATOR_OVERLAY},
                {"darken", PLUTOVG_OPERATOR_DARKEN},
                {"lighten", PLUTOVG_OPERATOR_LIGHTEN},
                {"color-dodge", PLUTOVG_OPERATOR_COLOR_DODGE},
                {"color-burn", PLUTOVG_OPERATOR_COLOR_BURN},
                {"hard-light", PLUTOVG_OPERATOR_HARD_LIGHT},
                {"soft-light", PLUTOVG_OPERATOR_SOFT_LIGHT},
                {"difference", PLUTOVG_OPERATOR_DIFFERENCE},
                {"exclusion", PLUTOVG_OPERATOR_EXCLUSION},
                {"hue", PLUTOVG_OPERATOR_HUE},
                {"saturation", PLUTOVG_OPERATOR_SATURATION},
                {"color", PLUTOVG_OPERATOR_COLOR},
                {"luminosity", PLUTOVG_OPERATOR_LUMINOSITY}
            };

            p.op = PLUTOVG_OPERATOR_SRC_OVER;
            auto mode = stringAttribute(fe, PropertyID::Mode);
            for(const auto& m : modes) {
                if(mode == m.name) {
                    p.op = m.op;
                }
            }

            p.in1 = resolveInput(fe, PropertyID::In, primitives);
            p.in2 = resolveInput(fe, PropertyID::In2, primitives);
            break;
        }
        case ElementID::FeFlood: {
            auto primitive = static_cast<const SVGFilterPrimitiveElement*>(fe);
            p.type = FilterPrimitive::Flood;
            splitAlpha(primitive->floodColor(), primitive->floodOpacity(), p);
            break;
        }
        case ElementID::FeComposite: {
            p.type = FilterPrimitive::Composite;
            auto op = fe->hasAttribute(PropertyID::Operator) ? stringAttribute(fe, PropertyID::Operator) : std::string_view("over");
            p.op = PLUTOVG_OPERATOR_SRC_OVER;
            if(op == "in") {
                p.op = PLUTOVG_OPERATOR_SRC_IN;
            } else if(op == "out") {
                p.op = PLUTOVG_OPERATOR_SRC_OUT;
            } else if(op == "atop") {
                p.op = PLUTOVG_OPERATOR_SRC_ATOP;
            } else if(op == "xor") {
                p.op = PLUTOVG_OPERATOR_XOR;
            } else if(op == "lighter") {
                p.op = PLUTOVG_OPERATOR_PLUS;
            } else if(op == "arithmetic") {
                p.arithmetic = true;
                p.k1 = numberAttribute(fe, PropertyID::K1, 0.f);
                p.k2 = numberAttribute(fe, PropertyID::K2, 0.f);
                p.k3 = numberAttribute(fe, PropertyID::K3, 0.f);
                p.k4 = numberAttribute(fe, PropertyID::K4, 0.f);
            }

            p.in1 = resolveInput(fe, PropertyID::In, primitives);
            p.in2 = resolveInput(fe, PropertyID::In2, primitives);
            break;
        }
        case ElementID::FeMerge:
            p.type = FilterPrimitive::Merge;
            for(const auto& node : fe->children()) {
                if(auto mergeNode = toSVGElement(node)) {
                    p.inputs.push_back(resolveInput(mergeNode, PropertyID::In, primitives));
                }
            }

            break;
        case ElementID::FeTile:
            p.type = FilterPrimitive::Tile;
            p.in1 = resolveInput(fe, PropertyID::In, primitives);
            break;
        case ElementID::FeImage:
            convertImage(fe, p);
            break;
        case ElementID::FeComponentTransfer:
            p.type = FilterPrimitive::ComponentTransfer;
            p.in1 = resolveInput(fe, PropertyID::In, primitives);
            for(const auto& node : fe->children()) {
                auto func = toSVGElement(node);
                if(func == nullptr)
                    continue;
                switch(func->id()) {
                case ElementID::FeFuncR: convertTransferFunction(func, p.funcR); break;
                case ElementID::FeFuncG: convertTransferFunction(func, p.funcG); break;
                case ElementID::FeFuncB: convertTransferFunction(func, p.funcB); break;
                case ElementID::FeFuncA: convertTransferFunction(func, p.funcA); break;
                default: break;
                }
            }

            break;
        case ElementID::FeColorMatrix:
            p.type = FilterPrimitive::ColorMatrix;
            p.in1 = resolveInput(fe, PropertyID::In, primitives);
            if(!convertColorMatrix(fe, p)) {
                // The default: an identity matrix.
                p.matrixKind = 0;
                p.values = { 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0 };
            }

            break;
        case ElementID::FeConvolveMatrix:
            p.type = FilterPrimitive::ConvolveMatrix;
            if(convertConvolveMatrix(fe, p)) {
                p.in1 = resolveInput(fe, PropertyID::In, primitives);
            } else {
                makeDummy(p);
            }

            break;
        case ElementID::FeMorphology: {
            p.type = FilterPrimitive::Morphology;
            p.op = stringAttribute(fe, PropertyID::Operator) == "dilate" ? 1 : 0;
            p.radiusX = scale.w;
            p.radiusY = scale.h;
            std::vector<float> list;
            if(numberListAttribute(fe, PropertyID::Radius, list)) {
                float rx = 0.f, ry = 0.f;
                if(list.size() == 2) {
                    rx = list[0];
                    ry = list[1];
                } else if(list.size() == 1) {
                    rx = ry = list[0];
                }

                if(approxZero(rx) && approxZero(ry)) {
                    rx = ry = 1.f;
                }

                if(approxZero(rx) && !approxZero(ry))
                    rx = 1.f;
                if(!approxZero(rx) && approxZero(ry))
                    ry = 1.f;
                if(!std::signbit(rx) && !std::signbit(ry)) {
                    p.radiusX = rx * scale.w;
                    p.radiusY = ry * scale.h;
                }
            }

            p.in1 = resolveInput(fe, PropertyID::In, primitives);
            break;
        }
        case ElementID::FeDisplacementMap: {
            p.type = FilterPrimitive::DisplacementMap;
            auto channel = [](std::string_view value) {
                if(value == "R") return 0;
                if(value == "G") return 1;
                if(value == "B") return 2;
                return 3;
            };

            p.in1 = resolveInput(fe, PropertyID::In, primitives);
            p.in2 = resolveInput(fe, PropertyID::In2, primitives);
            p.scale = numberAttribute(fe, PropertyID::Scale, 0.f) * (scale.w + scale.h) / 2.f;
            p.xChannel = channel(stringAttribute(fe, PropertyID::XChannelSelector));
            p.yChannel = channel(stringAttribute(fe, PropertyID::YChannelSelector));
            break;
        }
        case ElementID::FeTurbulence: {
            p.type = FilterPrimitive::Turbulence;
            std::vector<float> list;
            if(numberListAttribute(fe, PropertyID::BaseFrequency, list)) {
                float x = 0.f, y = 0.f;
                if(list.size() == 2) {
                    x = list[0];
                    y = list[1];
                } else if(list.size() == 1) {
                    x = y = list[0];
                }

                if(!std::signbit(x) && !std::signbit(y)) {
                    p.baseFrequencyX = x;
                    p.baseFrequencyY = y;
                }
            }

            float octaves = numberAttribute(fe, PropertyID::NumOctaves, 1.f);
            if(std::signbit(octaves))
                octaves = 0.f;
            p.numOctaves = static_cast<int>(std::round(octaves));
            p.seed = static_cast<int>(std::trunc(numberAttribute(fe, PropertyID::Seed, 0.f)));
            p.stitchTiles = stringAttribute(fe, PropertyID::StitchTiles) == "stitch";
            p.op = stringAttribute(fe, PropertyID::Type) == "fractalNoise" ? 1 : 0;
            break;
        }
        case ElementID::FeDiffuseLighting:
        case ElementID::FeSpecularLighting: {
            auto primitive = static_cast<const SVGFilterPrimitiveElement*>(fe);
            bool specular = fe->id() == ElementID::FeSpecularLighting;
            p.type = specular ? FilterPrimitive::SpecularLighting : FilterPrimitive::DiffuseLighting;
            bool valid = convertLightSource(fe, p.light);
            if(valid && specular) {
                p.specularExponent = numberAttribute(fe, PropertyID::SpecularExponent, 1.f);
                valid = p.specularExponent >= 1.f && p.specularExponent <= 128.f;
            }

            if(!valid) {
                makeDummy(p);
                break;
            }

            p.in1 = resolveInput(fe, PropertyID::In, primitives);
            p.surfaceScale = numberAttribute(fe, PropertyID::SurfaceScale, 1.f);
            p.lightingConstant = numberAttribute(fe, specular ? PropertyID::SpecularConstant : PropertyID::DiffuseConstant, 1.f);
            const auto& c = primitive->lightingColor();
            p.lightingColor = Color(c.red(), c.green(), c.blue(), 255);
            break;
        }
        default:
            continue;
        }

        p.rect = subregion;
        p.linearRGB = !static_cast<const SVGFilterPrimitiveElement*>(fe)->colorInterpolationSRGB();
        p.result = generateResult(fe, results);
        primitives.push_back(std::move(p));
    }

    return primitives;
}

static void collectFeImages(SVGElement* element, std::vector<SVGElement*>& feImages)
{
    for(const auto& child : element->children()) {
        if(auto childElement = toSVGElement(child)) {
            if(childElement->id() == ElementID::FeImage)
                feImages.push_back(childElement);
            collectFeImages(childElement, feImages);
        }
    }
}

void fixRecursiveFeImages(SVGElement* root)
{
    std::vector<SVGElement*> feImages;
    collectFeImages(root, feImages);
    std::vector<SVGElement*> targets;
    for(auto fe : feImages) {
        auto link = const_cast<SVGElement*>(hrefTarget(fe));
        if(link == nullptr || !link->hasFilter() || fe->parentElement() == nullptr)
            continue;
        const auto& filterId = fe->parentElement()->getAttribute(PropertyID::Id);
        std::string_view input(link->filter());
        while(true) {
            auto n = input.find("url(");
            if(n == std::string_view::npos)
                break;
            input.remove_prefix(n + 4);
            auto end = input.find(')');
            auto url = input.substr(0, end);
            stripLeadingAndTrailingSpaces(url);
            if(!url.empty() && (url.front() == '\'' || url.front() == '"')) {
                url.remove_prefix(1);
                if(!url.empty())
                    url.remove_suffix(1);
            }

            if(!url.empty() && url.front() == '#' && url.substr(1) == filterId)
                targets.push_back(link);
            if(end == std::string_view::npos)
                break;
            input.remove_prefix(end);
        }
    }

    for(auto element : targets) {
        element->clearFilter();
    }
}

enum class ConvertResult { Ok, Skip, Error };

static ConvertResult convertFilterElement(const SVGElement* node, const Rect& bbox, bool hasBBox, Filter& filter, bool regionOnly)
{
    auto chain = hrefChain(node);
    auto units = unitsAttribute(resolveFilterAttribute(chain, PropertyID::FilterUnits), PropertyID::FilterUnits, Units::ObjectBoundingBox);
    auto primitiveUnits = unitsAttribute(resolveFilterAttribute(chain, PropertyID::PrimitiveUnits), PropertyID::PrimitiveUnits, Units::UserSpaceOnUse);

    auto resolve = [&](PropertyID id, LengthDirection direction, float percent) {
        auto element = resolveFilterAttribute(chain, id);
        float value;
        if(lengthAttribute(element, id, units, direction, value))
            return value;
        LengthContext context(element, units);
        return context.valueForLength(Length(percent, LengthUnits::Percent), direction);
    };

    Rect rect(resolve(PropertyID::X, LengthDirection::Horizontal, -10.f),
        resolve(PropertyID::Y, LengthDirection::Vertical, -10.f),
        resolve(PropertyID::Width, LengthDirection::Horizontal, 120.f),
        resolve(PropertyID::Height, LengthDirection::Vertical, 120.f));
    if(!isNonZeroRect(rect))
        return ConvertResult::Error;
    if(units == Units::ObjectBoundingBox) {
        if(!hasBBox)
            return ConvertResult::Error;
        rect = bboxTransform(rect, bbox);
    }

    const SVGElement* withPrimitives = nullptr;
    for(auto link : chain) {
        if(link->id() != ElementID::Filter)
            return ConvertResult::Error;
        if(hasElementChildren(link)) {
            withPrimitives = link;
            break;
        }
    }

    // A link that does not end at a filter (or loops) is an error too.
    if(withPrimitives == nullptr)
        return ConvertResult::Error;
    filter.rect = rect;
    if(regionOnly)
        return ConvertResult::Ok;
    filter.primitives = collectPrimitives(withPrimitives, primitiveUnits, bbox, hasBBox, rect);
    if(filter.primitives.empty())
        return ConvertResult::Error;
    return ConvertResult::Ok;
}

// --- CSS filter functions (svgtypes' FilterValueListParser) -----------------------

static bool parseFunctionLength(std::string_view& input, Length& length, bool positive)
{
    // A number with an optional unit; no percentages.
    auto start = input;
    float value;
    if(!parseNumber(input, value))
        return false;
    size_t n = 0;
    while(n < input.size() && (IS_ALPHA(input[n]) || input[n] == '%'))
        ++n;
    std::string text(start.substr(0, start.size() - input.size() + n));
    input.remove_prefix(n);
    if(!length.parse(text, LengthNegativeMode::Allow))
        return false;
    if(length.units() == LengthUnits::Percent)
        return false;
    if(positive && std::signbit(length.value()))
        return false;
    return true;
}

static bool parseFunctionNumber(std::string_view& input, double& value)
{
    if(!input.empty() && input.front() == ')') {
        value = 1.0;
        return true;
    }

    float number;
    if(!parseNumber(input, number))
        return false;
    value = number;
    if(skipDelimiter(input, '%'))
        value /= 100.0;
    return !std::signbit(value);
}

static bool parseColorPrefix(std::string_view& input, Color& color)
{
    plutovg_color_t c;
    int length = plutovg_color_parse(&c, input.data(), input.length());
    if(length == 0)
        return false;
    // plutovg also takes a bare number; a color must start with a letter or '#'.
    if(!(IS_ALPHA(input.front()) || input.front() == '#'))
        return false;
    input.remove_prefix(length);
    color = Color(plutovg_color_to_argb32(&c));
    return true;
}

static Filter makeFunctionFilter(const Rect& bbox, FilterPrimitive primitive)
{
    Rect rect = (primitive.type == FilterPrimitive::DropShadow || primitive.type == FilterPrimitive::GaussianBlur) ? Rect(-0.5f, -0.5f, 2.f, 2.f) : Rect(-0.1f, -0.1f, 1.2f, 1.2f);
    rect = bboxTransform(rect, bbox);
    Filter filter;
    filter.rect = rect;
    primitive.rect = rect;
    primitive.linearRGB = false;
    primitive.result = "result";
    filter.primitives.push_back(std::move(primitive));
    return filter;
}

static void linearFunction(TransferFunction& func, float slope, float intercept)
{
    func.type = TransferFunction::Linear;
    func.slope = slope;
    func.intercept = intercept;
}

static bool resolveFiltersImpl(const SVGElement* element, std::vector<Filter>& filters, bool regionOnly)
{
    filters.clear();
    std::string_view input(element->filter());
    stripLeadingAndTrailingSpaces(input);
    if(input.empty() || input == "none")
        return true;

    auto bbox = element->fillBoundingBox();
    bool hasBBox = isNonZeroRect(bbox);
    bool hasInvalidUrls = false;
    auto color = element->color();
    LengthContext lengthContext(element);

    while(true) {
        skipOptionalSpaces(input);
        if(input.empty())
            break;
        if(skipString(input, "none")) {
            // `none` must be alone.
            filters.clear();
            return true;
        }

        size_t n = 0;
        while(n < input.size() && (IS_ALPHA(input[n]) || input[n] == '-'))
            ++n;
        auto name = input.substr(0, n);
        input.remove_prefix(n);
        skipOptionalSpaces(input);
        if(!skipDelimiter(input, '(')) {
            filters.clear();
            return true;
        }

        skipOptionalSpaces(input);
        FilterPrimitive p;
        p.in1.kind = FilterInput::SourceGraphic;
        bool ok = true;
        bool isUrl = false;
        std::string url;
        if(name == "blur") {
            p.type = FilterPrimitive::GaussianBlur;
            Length length(0.f, LengthUnits::None);
            if(input.empty() || input.front() != ')')
                ok = parseFunctionLength(input, length, true);
            float v = lengthContext.valueForLength(length, LengthDirection::Horizontal);
            p.stdDevX = p.stdDevY = v > 0.f ? v : 0.f;
        } else if(name == "drop-shadow") {
            p.type = FilterPrimitive::DropShadow;
            Color shadowColor = color;
            bool hasColor = false, isCurrentColor = false;
            if(!input.empty() && input.front() == ')') {
                ok = false;
            } else {
                if(skipString(input, "currentColor")) {
                    isCurrentColor = true;
                    skipOptionalSpaces(input);
                } else if(parseColorPrefix(input, shadowColor)) {
                    hasColor = true;
                    skipOptionalSpaces(input);
                }

                Length dx, dy, std(0.f, LengthUnits::None);
                ok = parseFunctionLength(input, dx, false);
                skipOptionalSpaces(input);
                ok = ok && parseFunctionLength(input, dy, false);
                skipOptionalSpaces(input);
                if(ok) {
                    auto saved = input;
                    if(parseFunctionLength(input, std, true)) {
                        skipOptionalSpaces(input);
                    } else {
                        input = saved;
                        std = Length(0.f, LengthUnits::None);
                    }

                    if(!hasColor && !isCurrentColor) {
                        if(skipString(input, "currentColor")) {
                        } else if(parseColorPrefix(input, shadowColor)) {
                            hasColor = true;
                            skipOptionalSpaces(input);
                        }
                    }
                }

                if(!hasColor)
                    shadowColor = color;
                p.dx = lengthContext.valueForLength(dx, LengthDirection::Horizontal);
                p.dy = lengthContext.valueForLength(dy, LengthDirection::Vertical);
                float s = lengthContext.valueForLength(std, LengthDirection::Horizontal);
                p.stdDevX = p.stdDevY = s > 0.f ? s : 0.f;
                p.color = Color(shadowColor.red(), shadowColor.green(), shadowColor.blue(), 255);
                p.opacity = shadowColor.alphaF();
            }
        } else if(name == "hue-rotate") {
            p.type = FilterPrimitive::ColorMatrix;
            p.matrixKind = 2;
            float degrees = 0.f;
            if(input.empty() || input.front() != ')') {
                float n;
                if(!parseNumber(input, n)) {
                    ok = false;
                } else if(skipString(input, "deg")) {
                    degrees = n;
                } else if(skipString(input, "grad")) {
                    degrees = n * 180.f / 200.f;
                } else if(skipString(input, "rad")) {
                    degrees = n * 180.f / 3.14159265358979f;
                } else if(skipString(input, "turn")) {
                    degrees = n * 360.f;
                } else if(n == 0.f) {
                    degrees = 0.f;
                } else {
                    ok = false;
                }
            }

            p.values = { degrees };
        } else if(name == "brightness" || name == "contrast" || name == "grayscale" || name == "invert"
            || name == "opacity" || name == "saturate" || name == "sepia") {
            double amount;
            ok = parseFunctionNumber(input, amount);
            float a = static_cast<float>(amount);
            float m = std::min(a, 1.f);
            if(name == "brightness") {
                p.type = FilterPrimitive::ComponentTransfer;
                linearFunction(p.funcR, a, 0.f);
                linearFunction(p.funcG, a, 0.f);
                linearFunction(p.funcB, a, 0.f);
            } else if(name == "contrast") {
                p.type = FilterPrimitive::ComponentTransfer;
                linearFunction(p.funcR, a, -(0.5f * a) + 0.5f);
                linearFunction(p.funcG, a, -(0.5f * a) + 0.5f);
                linearFunction(p.funcB, a, -(0.5f * a) + 0.5f);
            } else if(name == "invert") {
                p.type = FilterPrimitive::ComponentTransfer;
                for(auto func : { &p.funcR, &p.funcG, &p.funcB }) {
                    func->type = TransferFunction::Table;
                    func->values = { m, 1.f - m };
                }
            } else if(name == "opacity") {
                p.type = FilterPrimitive::ComponentTransfer;
                p.funcA.type = TransferFunction::Table;
                p.funcA.values = { 0.f, m };
            } else if(name == "saturate") {
                p.type = FilterPrimitive::ColorMatrix;
                p.matrixKind = 1;
                p.values = { a >= 0.f ? a : 0.f };
            } else if(name == "grayscale") {
                float k = 1.f - m;
                p.type = FilterPrimitive::ColorMatrix;
                p.matrixKind = 0;
                p.values = {
                    0.2126f + 0.7874f * k, 0.7152f - 0.7152f * k, 0.0722f - 0.0722f * k, 0, 0,
                    0.2126f - 0.2126f * k, 0.7152f + 0.2848f * k, 0.0722f - 0.0722f * k, 0, 0,
                    0.2126f - 0.2126f * k, 0.7152f - 0.7152f * k, 0.0722f + 0.9278f * k, 0, 0,
                    0, 0, 0, 1, 0
                };
            } else {
                float k = 1.f - m;
                p.type = FilterPrimitive::ColorMatrix;
                p.matrixKind = 0;
                p.values = {
                    0.393f + 0.607f * k, 0.769f - 0.769f * k, 0.189f - 0.189f * k, 0, 0,
                    0.349f - 0.349f * k, 0.686f + 0.314f * k, 0.168f - 0.168f * k, 0, 0,
                    0.272f - 0.272f * k, 0.534f - 0.534f * k, 0.131f + 0.869f * k, 0, 0,
                    0, 0, 0, 1, 0
                };
            }
        } else if(name == "url") {
            isUrl = true;
            if(!skipDelimiter(input, '#')) {
                ok = false;
            } else {
                size_t m = 0;
                while(m < input.size() && input[m] != ' ' && input[m] != ')')
                    ++m;
                url.assign(input.substr(0, m));
                input.remove_prefix(m);
                ok = !url.empty();
            }
        } else {
            ok = false;
        }

        if(ok) {
            skipOptionalSpaces(input);
            ok = skipDelimiter(input, ')');
        }

        if(!ok) {
            // The whole list is skipped on an error.
            filters.clear();
            return true;
        }

        if(isUrl) {
            auto target = element->rootElement()->getElementById(url);
            if(target == nullptr) {
                hasInvalidUrls = true;
                continue;
            }

            Filter filter;
            switch(convertFilterElement(target, bbox, hasBBox, filter, regionOnly)) {
            case ConvertResult::Ok:
                filters.push_back(std::move(filter));
                break;
            case ConvertResult::Skip:
                break;
            case ConvertResult::Error:
                hasInvalidUrls = true;
                break;
            }
        } else if(hasBBox) {
            // Filter functions need an object bounding box (or are skipped).
            filters.push_back(makeFunctionFilter(bbox, std::move(p)));
        }
    }

    if(filters.empty() && hasInvalidUrls)
        return false;
    return true;
}

bool resolveFilters(const SVGElement* element, std::vector<Filter>& filters)
{
    return resolveFiltersImpl(element, filters, false);
}

Rect SVGElement::filterBoundingBox() const
{
    if(!hasFilter())
        return Rect::Invalid;
    std::vector<Filter> filters;
    if(!resolveFiltersImpl(this, filters, true) || filters.empty())
        return Rect::Invalid;
    auto rect = filters.front().rect;
    for(const auto& filter : filters)
        rect.unite(filter.rect);
    return rect;
}

} // namespace lunasvg
