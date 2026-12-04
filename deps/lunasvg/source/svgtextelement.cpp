#include "svgtextelement.h"
#include "svggeometryelement.h"
#include "svglayoutstate.h"
#include "svgparserutils.h"
#include "svgrenderstate.h"

#include "svg_textlayout.h"

#include <cmath>
#include <optional>

namespace lunasvg {

namespace {

std::string_view trimmed(std::string_view s)
{
    stripLeadingAndTrailingSpaces(s);
    return s;
}

// The attributes for which svgtree resolves `inherit` (others keep it as an invalid value).
bool allowsInherit(PropertyID id)
{
    switch(id) {
    case PropertyID::Font_Variation_Settings:
    case PropertyID::Paint_Order:
    case PropertyID::TextLength:
    case PropertyID::LengthAdjust:
    case PropertyID::StartOffset:
        return false;
    default:
        return true;
    }
}

// An attribute's value as usvg's svgtree holds it: `inherit` takes the
// parent's, and `font-kerning` counts only from CSS.
const std::string* rawAttribute(const SVGElement* element, PropertyID id)
{
    while(element) {
        auto attribute = element->findAttribute(id);
        if(attribute == nullptr || (id == PropertyID::Font_Kerning && attribute->specificity() == 0x1))
            return nullptr;
        if(!allowsInherit(id) || trimmed(attribute->value()) != "inherit")
            return &attribute->value();
        element = element->parentElement();
    }

    return nullptr;
}

// svgtypes' number list; nullopt when it does not parse.
std::optional<std::vector<float>> parseNumberList(std::string_view input)
{
    std::vector<float> values;
    stripLeadingAndTrailingSpaces(input);
    while(!input.empty()) {
        float value;
        if(!parseNumber(input, value))
            return std::nullopt;
        values.push_back(value);
        skipOptionalSpacesOrComma(input);
    }

    return values;
}

struct Found {
    const SVGElement* element = nullptr;
    std::string_view value;
    explicit operator bool() const { return element != nullptr; }
};

// svgtree's `find_attribute` for an inheritable property: the nearest element that has it.
Found findInherited(const SVGElement* element, PropertyID id)
{
    for(; element; element = element->parentElement()) {
        if(auto value = rawAttribute(element, id)) {
            return {element, trimmed(*value)};
        }
    }

    return {};
}

// ... and for a non-inheritable one: the element or its parent.
Found findOwnOrParent(const SVGElement* element, PropertyID id)
{
    if(auto value = rawAttribute(element, id))
        return {element, trimmed(*value)};
    if(auto parent = element->parentElement()) {
        if(auto value = rawAttribute(parent, id)) {
            return {parent, trimmed(*value)};
        }
    }

    return {};
}

std::optional<float> resolveLength(const SVGElement* element, std::string_view text, LengthDirection direction)
{
    Length length;
    if(!length.parse(text, LengthNegativeMode::Allow))
        return std::nullopt;
    return LengthContext(element).valueForLength(length, direction);
}

// usvg's `resolve_length`: the nearest value, in the units of the element that has it.
float resolveInheritedLength(const SVGElement* element, PropertyID id, float defaultValue)
{
    auto found = findInherited(element, id);
    if(!found)
        return defaultValue;
    return resolveLength(found.element, found.value, LengthDirection::Diagonal).value_or(defaultValue);
}

size_t utf8Length(const std::string& text)
{
    size_t count = 0;
    for(unsigned char c : text) {
        if((c & 0xC0) != 0x80) {
            ++count;
        }
    }

    return count;
}

const SVGTextNode* toTextNode(const SVGNode* node)
{
    return node->isTextNode() ? static_cast<const SVGTextNode*>(node) : nullptr;
}

size_t countChars(const SVGElement* element)
{
    size_t count = 0;
    for(const auto& child : element->children()) {
        if(auto text = toTextNode(child.get())) {
            count += utf8Length(text->data());
        } else if(auto childElement = toSVGElement(child.get())) {
            count += countChars(childElement);
        }
    }

    return count;
}

struct CharacterPosition {
    std::optional<float> x, y, dx, dy;
};

// usvg's `resolve_positions_list` (`textPath` positions are ignored).
void resolvePositions(const SVGElement* element, std::vector<CharacterPosition>& list, size_t& offset)
{
    if(element->id() == ElementID::Text || element->id() == ElementID::Tspan) {
        auto positioning = static_cast<const SVGTextPositioningElement*>(element);
        auto count = countChars(element);
        LengthContext lengthContext(element);
        auto apply = [&](const LengthList& values, LengthDirection direction, std::optional<float> CharacterPosition::*field) {
            auto length = std::min(values.size(), count);
            for(size_t i = 0; i < length && offset + i < list.size(); ++i) {
                list[offset + i].*field = lengthContext.valueForLength(values[i], direction);
            }
        };

        apply(positioning->x(), LengthDirection::Horizontal, &CharacterPosition::x);
        apply(positioning->y(), LengthDirection::Vertical, &CharacterPosition::y);
        apply(positioning->dx(), LengthDirection::Horizontal, &CharacterPosition::dx);
        apply(positioning->dy(), LengthDirection::Vertical, &CharacterPosition::dy);
    }

    for(const auto& child : element->children()) {
        if(auto text = toTextNode(child.get())) {
            offset += utf8Length(text->data());
        } else if(auto childElement = toSVGElement(child.get())) {
            resolvePositions(childElement, list, offset);
        }
    }
}

// usvg's `resolve_rotate_list`.
void resolveRotation(const SVGElement* element, std::vector<float>& list, size_t& offset, float& last)
{
    auto attribute = element->findAttribute(PropertyID::Rotate);
    if(auto parsed = attribute ? parseNumberList(attribute->value()) : std::nullopt) {
        const auto& rotate = *parsed;
        auto count = countChars(element);
        for(size_t i = 0; i < count && offset + i < list.size(); ++i) {
            if(i < rotate.size())
                last = rotate[i];
            list[offset + i] = last;
        }
    }

    for(const auto& child : element->children()) {
        if(auto text = toTextNode(child.get())) {
            offset += utf8Length(text->data());
        } else if(auto childElement = toSVGElement(child.get())) {
            resolveRotation(childElement, list, offset, last);
        }
    }
}

struct StretchValue {
    nzi::FontStretch stretch;
    float width; // the `wdth` axis value
};

StretchValue convertFontStretch(const SVGElement* element)
{
    auto found = findInherited(element, PropertyID::Font_Stretch);
    auto value = found.value;
    if(value == "narrower" || value == "condensed")
        return {75, 75.f};
    if(value == "ultra-condensed")
        return {50, 50.f};
    if(value == "extra-condensed")
        return {62, 62.5f};
    if(value == "semi-condensed")
        return {87, 87.5f};
    if(value == "semi-expanded")
        return {112, 112.5f};
    if(value == "wider" || value == "expanded")
        return {125, 125.f};
    if(value == "extra-expanded")
        return {150, 150.f};
    if(value == "ultra-expanded")
        return {200, 200.f};
    return {100, 100.f};
}

// usvg's `resolve_font_weight`: from the root down, `bolder` and `lighter` step from the parent's.
uint16_t resolveFontWeight(const SVGElement* element)
{
    std::vector<const SVGElement*> chain;
    for(; element; element = element->parentElement())
        chain.push_back(element);
    int weight = 400;
    for(auto it = chain.rbegin(); it != chain.rend(); ++it) {
        auto attribute = (*it)->findAttribute(PropertyID::Font_Weight);
        if(attribute == nullptr)
            continue;
        auto value = trimmed(attribute->value());
        if(value == "normal") {
            weight = 400;
        } else if(value == "bold") {
            weight = 700;
        } else if(value.size() == 3 && value[0] >= '1' && value[0] <= '9' && value[1] == '0' && value[2] == '0') {
            weight = (value[0] - '0') * 100;
        } else if(value == "bolder") {
            weight = std::clamp(weight + (weight == 400 ? 300 : 100), 100, 900);
        } else if(value == "lighter") {
            weight = std::clamp(weight - (weight == 400 ? 200 : 100), 100, 900);
        }
    }

    return weight;
}

uint32_t makeTag(std::string_view tag)
{
    return (uint32_t(uint8_t(tag[0])) << 24) | (uint32_t(uint8_t(tag[1])) << 16) | (uint32_t(uint8_t(tag[2])) << 8) | uint32_t(uint8_t(tag[3]));
}

// usvg's `parse_font_variation_settings`.
std::vector<nzi::FontVariation> parseFontVariations(const SVGElement* element)
{
    std::vector<nzi::FontVariation> variations;
    auto found = findInherited(element, PropertyID::Font_Variation_Settings);
    if(!found || found.value.empty())
        return variations;
    std::string lower(found.value);
    for(auto& c : lower)
        c = std::tolower((unsigned char)c);
    if(lower == "normal")
        return variations;
    auto value = found.value;
    while(!value.empty()) {
        auto comma = value.find(',');
        auto part = trimmed(value.substr(0, comma));
        value = comma == std::string_view::npos ? std::string_view() : value.substr(comma + 1);
        if(part.empty() || (part.front() != '"' && part.front() != '\''))
            continue;
        auto quote = part.front();
        part.remove_prefix(1);
        auto end = part.find(quote);
        auto tag = part.substr(0, end);
        part = end == std::string_view::npos ? std::string_view() : part.substr(end + 1);
        if(tag.size() != 4)
            continue;
        part = trimmed(part);
        std::string number(part);
        char* parsedEnd = nullptr;
        float number_value = std::strtof(number.c_str(), &parsedEnd);
        if(number.empty() || parsedEnd != number.c_str() + number.size() || !std::isfinite(number_value))
            continue;
        variations.push_back({makeTag(tag), number_value});
    }

    return variations;
}

// usvg's `convert_font`.
nzi::FontSpec convertFont(const SVGElement* element)
{
    nzi::FontSpec font;
    auto style = findInherited(element, PropertyID::Font_Style).value;
    if(style == "italic") {
        font.style = nzi::FontStyle::Italic;
    } else if(style == "oblique") {
        font.style = nzi::FontStyle::Oblique;
    }

    auto stretch = convertFontStretch(element);
    font.stretch = stretch.stretch;
    font.weight = resolveFontWeight(element);
    font.variations = parseFontVariations(element);

    auto hasAxis = [&](const char* tag) {
        auto t = makeTag(tag);
        for(const auto& v : font.variations) {
            if(v.tag == t) {
                return true;
            }
        }

        return false;
    };

    bool hasWght = hasAxis("wght");
    bool hasWdth = hasAxis("wdth");
    bool hasItal = hasAxis("ital");
    bool hasSlnt = hasAxis("slnt");
    if(!hasWght)
        font.variations.push_back({makeTag("wght"), float(font.weight)});
    if(!hasWdth && stretch.width != 100.f)
        font.variations.push_back({makeTag("wdth"), stretch.width});
    if(!hasItal && font.style == nzi::FontStyle::Italic)
        font.variations.push_back({makeTag("ital"), 1.f});
    if(!hasSlnt && font.style == nzi::FontStyle::Oblique)
        font.variations.push_back({makeTag("slnt"), -12.f});

    auto families = findInherited(element, PropertyID::Font_Family);
    if(!nzi::parseFontFamilies(std::string(families.value), font.families))
        font.families.clear();
    if(font.families.empty()) {
        nzi::FamilyName name;
        name.name = "Times New Roman";
        font.families.push_back(name);
    }

    return font;
}

// svgtypes' `PaintOrder` as usvg maps it: true when the stroke is painted first.
bool parseStrokeFirst(std::string_view text)
{
    enum Kind { Fill, Stroke, Markers };
    Kind order[3] = {Fill, Stroke, Markers};
    size_t count = 0;
    while(!text.empty() && count < 3) {
        stripLeadingSpaces(text);
        size_t n = 0;
        while(n < text.size() && (IS_ALPHA(text[n]) || IS_NUM(text[n]) || text[n] == '-' || text[n] == '_'))
            ++n;
        auto name = text.substr(0, n);
        text.remove_prefix(n);
        stripLeadingSpaces(text);
        Kind kind;
        if(name == "fill") {
            kind = Fill;
        } else if(name == "stroke") {
            kind = Stroke;
        } else if(name == "markers") {
            kind = Markers;
        } else {
            return false;
        }

        size_t index = count;
        while(index < 3 && order[index] != kind)
            ++index;
        if(index == 3)
            return false;
        for(size_t i = index; i > count; --i)
            order[i] = order[i - 1];
        order[count++] = kind;
    }

    return order[0] == Stroke || (order[0] == Markers && order[1] == Stroke);
}

nzi::DominantBaseline parseDominantBaseline(std::string_view value)
{
    using D = nzi::DominantBaseline;
    static const std::pair<std::string_view, D> table[] = {
        {"auto", D::Auto}, {"use-script", D::UseScript}, {"no-change", D::NoChange}, {"reset-size", D::ResetSize},
        {"ideographic", D::Ideographic}, {"alphabetic", D::Alphabetic}, {"hanging", D::Hanging},
        {"mathematical", D::Mathematical}, {"central", D::Central}, {"middle", D::Middle},
        {"text-after-edge", D::TextAfterEdge}, {"text-before-edge", D::TextBeforeEdge},
    };

    for(const auto& [name, v] : table) {
        if(name == value) {
            return v;
        }
    }

    return D::Auto;
}

nzi::AlignmentBaseline parseAlignmentBaseline(std::string_view value)
{
    using A = nzi::AlignmentBaseline;
    static const std::pair<std::string_view, A> table[] = {
        {"auto", A::Auto}, {"baseline", A::Baseline}, {"before-edge", A::BeforeEdge},
        {"text-before-edge", A::TextBeforeEdge}, {"middle", A::Middle}, {"central", A::Central},
        {"after-edge", A::AfterEdge}, {"text-after-edge", A::TextAfterEdge}, {"ideographic", A::Ideographic},
        {"alphabetic", A::Alphabetic}, {"hanging", A::Hanging}, {"mathematical", A::Mathematical},
    };

    for(const auto& [name, v] : table) {
        if(name == value) {
            return v;
        }
    }

    return A::Auto;
}

// usvg's `convert_baseline_shift`: the shifts of the element and its
// ancestors up to (not including) the `text` element.
std::vector<nzi::BaselineShift> convertBaselineShift(const SVGElement* element)
{
    std::vector<nzi::BaselineShift> shifts;
    bool allBaseline = true;
    for(; element && element->id() != ElementID::Text; element = element->parentElement()) {
        auto value = rawAttribute(element, PropertyID::Baseline_Shift);
        if(value == nullptr)
            continue;
        nzi::BaselineShift shift;
        Length length;
        auto text = trimmed(*value);
        if(length.parse(text, LengthNegativeMode::Allow)) {
            shift.kind = nzi::BaselineShift::Number;
            auto fontSize = element->font_size();
            switch(length.units()) {
            case LengthUnits::Percent:
                shift.value = fontSize * length.value() / 100.f;
                break;
            case LengthUnits::Em:
                shift.value = length.value() * fontSize;
                break;
            case LengthUnits::Ex:
                shift.value = length.value() * fontSize / 2.f;
                break;
            default:
                shift.value = length.value();
                break;
            }
        } else if(text == "sub") {
            shift.kind = nzi::BaselineShift::Subscript;
        } else if(text == "super") {
            shift.kind = nzi::BaselineShift::Superscript;
        }

        allBaseline &= shift.kind == nzi::BaselineShift::Baseline;
        shifts.push_back(shift);
    }

    if(allBaseline)
        shifts.clear();
    return shifts;
}

bool hasDecoration(const SVGElement* element, std::string_view name)
{
    auto value = rawAttribute(element, PropertyID::Text_Decoration);
    if(value == nullptr)
        return false;
    std::string_view text(*value);
    while(!text.empty()) {
        auto space = text.find(' ');
        if(text.substr(0, space) == name)
            return true;
        if(space == std::string_view::npos)
            break;
        text.remove_prefix(space + 1);
    }

    return false;
}

class ChunkCollector {
public:
    ChunkCollector(nzi::TextInput& input, std::vector<Path>& paths,
        std::vector<const SVGTextContentElement*>& owners, const std::vector<CharacterPosition>& positions)
        : m_input(input), m_paths(paths), m_owners(owners), m_positions(positions)
    {}

    void collect(const SVGElement* parent);

private:
    int ownerIndex(const SVGTextContentElement* element);
    bool resolveTextFlow(const SVGTextPathElement* element);
    nzi::TextSpan makeSpan(const SVGTextContentElement* element);
    void decoration(const SVGTextContentElement* element, std::string_view name, int& fill, int& stroke);

    nzi::TextInput& m_input;
    std::vector<Path>& m_paths;
    std::vector<const SVGTextContentElement*>& m_owners;
    const std::vector<CharacterPosition>& m_positions;
    size_t m_chars = 0;
    size_t m_chunkBytes = 0;
    bool m_splitChunk = false;
    int m_textPath = -1;
    float m_startOffset = 0.f;
};

int ChunkCollector::ownerIndex(const SVGTextContentElement* element)
{
    for(size_t i = 0; i < m_owners.size(); ++i) {
        if(m_owners[i] == element) {
            return int(i);
        }
    }

    m_owners.push_back(element);
    return int(m_owners.size() - 1);
}

// usvg's `resolve_text_flow`.
bool ChunkCollector::resolveTextFlow(const SVGTextPathElement* element)
{
    auto target = element->getTargetElement(element->document());
    if(target == nullptr || !target->isGeometryElement())
        return false;
    auto geometry = static_cast<SVGGeometryElement*>(target);
    Path shape;
    geometry->updateShape(shape);
    if(shape.isNull() || shape.isEmpty())
        return false;
    Path path(plutovg_path_clone(shape.data()));
    auto transform = geometry->localTransform();
    plutovg_path_transform(path.data(), &transform.matrix());

    float startOffset = 0.f;
    if(auto value = rawAttribute(element, PropertyID::StartOffset)) {
        Length length;
        if(length.parse(trimmed(*value), LengthNegativeMode::Allow)) {
            if(length.units() == LengthUnits::Percent) {
                startOffset = nzi::pathLength(path.data()) * length.value() / 100.f;
            } else {
                startOffset = LengthContext(element).valueForLength(length, LengthDirection::Diagonal);
            }
        }
    }

    m_textPath = int(m_input.paths.size());
    m_startOffset = startOffset;
    m_input.paths.push_back(path.data());
    m_paths.push_back(std::move(path));
    return true;
}

// usvg's `resolve_decoration`: a decoration declared on any ancestor is
// painted with the fill and stroke of the nearest element within the text
// that declares it, else of the `text` element.
void ChunkCollector::decoration(const SVGTextContentElement* element, std::string_view name, int& fill, int& stroke)
{
    bool declared = false;
    for(auto e = static_cast<const SVGElement*>(element); e; e = e->parentElement()) {
        if(hasDecoration(e, name)) {
            declared = true;
            break;
        }
    }

    if(!declared)
        return;
    for(auto e = static_cast<const SVGElement*>(element); e; e = e->parentElement()) {
        if(hasDecoration(e, name) || e->id() == ElementID::Text) {
            if(!e->isTextContentElement())
                break;
            auto index = ownerIndex(static_cast<const SVGTextContentElement*>(e));
            fill = 2 * index;
            stroke = 2 * index + 1;
            return;
        }
    }
}

nzi::TextSpan ChunkCollector::makeSpan(const SVGTextContentElement* element)
{
    nzi::TextSpan span;
    auto index = ownerIndex(element);
    span.fill = 2 * index;
    span.stroke = 2 * index + 1;
    span.strokeFirst = parseStrokeFirst(findInherited(element, PropertyID::Paint_Order).value);
    span.font = convertFont(element);
    span.fontSize = element->font_size();
    span.smallCaps = findInherited(element, PropertyID::Font_Variant).value == "small-caps";

    // `kerning="0"` or `font-kerning: none` turn kerning off.
    if(auto found = findOwnOrParent(element, PropertyID::Kerning)) {
        auto value = resolveLength(found.element, found.value, LengthDirection::Diagonal);
        if(value && *value == 0.f) {
            span.applyKerning = false;
        }
    }

    if(findInherited(element, PropertyID::Font_Kerning).value == "none")
        span.applyKerning = false;
    span.opticalSizingAuto = findInherited(element, PropertyID::Font_Optical_Sizing).value != "none";

    decoration(element, "underline", span.underlineFill, span.underlineStroke);
    decoration(element, "overline", span.overlineFill, span.overlineStroke);
    decoration(element, "line-through", span.lineThroughFill, span.lineThroughStroke);

    span.visible = !element->isVisibilityHidden();
    span.dominantBaseline = parseDominantBaseline(findInherited(element, PropertyID::Dominant_Baseline).value);
    if(span.dominantBaseline == nzi::DominantBaseline::NoChange) {
        auto parent = element->parentElement();
        span.dominantBaseline = parent ? parseDominantBaseline(findInherited(parent, PropertyID::Dominant_Baseline).value) : nzi::DominantBaseline::Auto;
    }

    span.alignmentBaseline = parseAlignmentBaseline(findOwnOrParent(element, PropertyID::Alignment_Baseline).value);
    span.baselineShift = convertBaselineShift(element);
    span.letterSpacing = resolveInheritedLength(element, PropertyID::Letter_Spacing, 0.f);
    span.wordSpacing = resolveInheritedLength(element, PropertyID::Word_Spacing, 0.f);
    if(auto value = rawAttribute(element, PropertyID::TextLength)) {
        auto length = resolveLength(element, trimmed(*value), LengthDirection::Diagonal);
        if(length && *length >= 0.f) {
            span.textLength = *length;
        }
    }

    if(findOwnOrParent(element, PropertyID::LengthAdjust).value == "spacingAndGlyphs")
        span.lengthAdjust = nzi::LengthAdjust::SpacingAndGlyphs;
    return span;
}

// usvg's `collect_text_chunks_impl`.
void ChunkCollector::collect(const SVGElement* parent)
{
    for(const auto& child : parent->children()) {
        if(auto element = toSVGElement(child.get())) {
            bool isTextPath = element->id() == ElementID::TextPath;
            if(isTextPath) {
                // `textPath` can only be a direct `text` child, and an invalid one is skipped.
                if(parent->id() != ElementID::Text || !resolveTextFlow(static_cast<const SVGTextPathElement*>(element))) {
                    m_chars += countChars(element);
                    continue;
                }

                m_splitChunk = true;
            }

            if(element->isTextContentElement())
                collect(element);
            else
                m_chars += countChars(element);
            m_textPath = -1;
            m_startOffset = 0.f;
            // The character after a `textPath` starts a new chunk too.
            if(isTextPath)
                m_splitChunk = true;
            continue;
        }

        auto textNode = toTextNode(child.get());
        if(textNode == nullptr)
            continue;
        const auto& data = textNode->data();
        if(parent->isDisplayNone() || !parent->isTextContentElement()) {
            m_chars += utf8Length(data);
            continue;
        }

        auto content = static_cast<const SVGTextContentElement*>(parent);
        if(!(content->font_size() > 0.f)) {
            m_chars += utf8Length(data);
            continue;
        }

        auto anchorValue = findInherited(parent, PropertyID::Text_Anchor).value;
        auto anchor = nzi::TextAnchor::Start;
        if(anchorValue == "middle") {
            anchor = nzi::TextAnchor::Middle;
        } else if(anchorValue == "end") {
            anchor = nzi::TextAnchor::End;
        }

        auto span = makeSpan(content);
        bool isNewSpan = true;
        size_t i = 0;
        while(i < data.size()) {
            size_t length = 1;
            auto lead = (unsigned char)data[i];
            if(lead >= 0xF0) {
                length = 4;
            } else if(lead >= 0xE0) {
                length = 3;
            } else if(lead >= 0xC0) {
                length = 2;
            }

            length = std::min(length, data.size() - i);
            auto character = std::string_view(data).substr(i, length);
            CharacterPosition position;
            if(m_chars < m_positions.size())
                position = m_positions[m_chars];
            bool isNewChunk = position.x || position.y || m_splitChunk || m_input.chunks.empty();
            m_splitChunk = false;
            if(isNewChunk) {
                m_chunkBytes = 0;
                nzi::TextChunk chunk;
                chunk.x = position.x;
                chunk.y = position.y;
                chunk.anchor = anchor;
                chunk.textPath = m_textPath;
                chunk.startOffset = m_startOffset;
                chunk.text.assign(character);
                chunk.spans.push_back(span);
                chunk.spans.back().start = 0;
                chunk.spans.back().end = length;
                m_input.chunks.push_back(std::move(chunk));
            } else if(isNewSpan) {
                auto& chunk = m_input.chunks.back();
                chunk.text.append(character);
                chunk.spans.push_back(span);
                chunk.spans.back().start = m_chunkBytes;
                chunk.spans.back().end = m_chunkBytes + length;
            } else {
                auto& chunk = m_input.chunks.back();
                chunk.text.append(character);
                chunk.spans.back().end += length;
            }

            isNewSpan = false;
            m_chars += 1;
            m_chunkBytes += length;
            i += length;
        }
    }
}

} // namespace

SVGTextContentElement::SVGTextContentElement(Document* document, ElementID id)
    : SVGGraphicsElement(document, id)
{
}

void SVGTextContentElement::layoutElement(const SVGLayoutState& state)
{
    m_fill = getPaintServer(state.fill(), state.fill_opacity());
    m_stroke = getPaintServer(state.stroke(), state.stroke_opacity());
    m_strokeData = getStrokeData(state);
    m_fill_rule = state.fill_rule();
    m_clip_rule = state.clip_rule();
    SVGGraphicsElement::layoutElement(state);
}

SVGTextPositioningElement::SVGTextPositioningElement(Document* document, ElementID id)
    : SVGTextContentElement(document, id)
    , m_x(PropertyID::X, LengthDirection::Horizontal, LengthNegativeMode::Allow)
    , m_y(PropertyID::Y, LengthDirection::Vertical, LengthNegativeMode::Allow)
    , m_dx(PropertyID::Dx, LengthDirection::Horizontal, LengthNegativeMode::Allow)
    , m_dy(PropertyID::Dy, LengthDirection::Vertical, LengthNegativeMode::Allow)
    , m_rotate(PropertyID::Rotate)
{
    addProperty(m_x);
    addProperty(m_y);
    addProperty(m_dx);
    addProperty(m_dy);
    addProperty(m_rotate);
}

SVGTSpanElement::SVGTSpanElement(Document* document)
    : SVGTextPositioningElement(document, ElementID::Tspan)
{
}

SVGTextPathElement::SVGTextPathElement(Document* document)
    : SVGTextPositioningElement(document, ElementID::TextPath)
    , SVGURIReference(this)
{
}

SVGTextElement::SVGTextElement(Document* document)
    : SVGTextPositioningElement(document, ElementID::Text)
{
}

void SVGTextElement::layout(SVGLayoutState& state)
{
    SVGTextPositioningElement::layout(state);
    buildLayout();
}

void SVGTextElement::buildLayout()
{
    m_outlines.clear();
    m_fillBoundingBox = Rect::Empty;
    m_strokeBoundingBox = Rect::Empty;

    auto total = countChars(this);
    if(total == 0)
        return;
    std::vector<CharacterPosition> positions(total);
    size_t offset = 0;
    resolvePositions(this, positions, offset);

    nzi::TextInput input;
    input.rotate.assign(total, 0.f);
    offset = 0;
    float lastRotation = 0.f;
    resolveRotation(this, input.rotate, offset, lastRotation);
    input.dx.reserve(total);
    input.dy.reserve(total);
    for(const auto& position : positions) {
        input.dx.push_back(position.dx.value_or(0.f));
        input.dy.push_back(position.dy.value_or(0.f));
    }

    auto writingMode = findInherited(this, PropertyID::Writing_Mode).value;
    input.vertical = writingMode == "tb" || writingMode == "tb-rl" || writingMode == "vertical-rl" || writingMode == "vertical-lr";

    // The scale of the absolute transform sets the accuracy of text on a path.
    auto transform = Transform::Identity;
    for(const SVGElement* element = this; element; element = element->parentElement())
        transform = element->localTransform() * transform;
    const auto& m = transform.matrix();
    auto sx = std::sqrt(m.a * m.a + m.b * m.b);
    auto sy = std::sqrt(m.c * m.c + m.d * m.d);
    input.absScale = std::sqrt(sx * sy);

    std::vector<Path> paths;
    std::vector<const SVGTextContentElement*> owners;
    ChunkCollector(input, paths, owners, positions).collect(this);
    if(input.chunks.empty())
        return;

    nzi::TextOutput output;
    if(!nzi::layoutText(input, output))
        return;

    auto strokeBox = Rect::Invalid;
    for(auto& out : output.paths) {
        SVGTextOutline outline;
        outline.path = Path(out.path);
        out.path = nullptr;
        auto index = out.fill >= 0 ? out.fill / 2 : (out.stroke >= 0 ? out.stroke / 2 : -1);
        if(index < 0 || size_t(index) >= owners.size())
            continue;
        outline.owner = owners[index];
        outline.strokeFirst = out.strokeFirst;
        outline.visible = out.visible;
        auto box = outline.path.boundingRect();
        if(outline.owner->stroke().isRenderable())
            box.inflate(outline.owner->strokeData().lineWidth() / 2.f);
        strokeBox.unite(box);
        m_outlines.push_back(std::move(outline));
    }

    m_fillBoundingBox = Rect(output.bbox.x, output.bbox.y, output.bbox.w, output.bbox.h);
    m_strokeBoundingBox = strokeBox.isValid() ? strokeBox : m_fillBoundingBox;
}

void SVGTextElement::render(SVGRenderState& state) const
{
    if(m_outlines.empty() || isDisplayNone())
        return;
    SVGBlendInfo blendInfo(this);
    SVGRenderState newState(this, state, localTransform());
    newState.beginGroup(blendInfo);
    const auto& transform = newState.currentTransform();
    for(const auto& outline : m_outlines) {
        if(!outline.visible)
            continue;
        const auto* owner = outline.owner;
        if(newState.mode() == SVGRenderMode::Clipping) {
            // usvg fills every text path of a clip path, whatever its paint.
            newState->setColor(Color::White);
            newState->fillPath(outline.path, owner->clip_rule(), transform);
            continue;
        }

        auto fill = [&] {
            if(owner->fill().applyPaint(newState)) {
                newState->fillPath(outline.path, owner->fill_rule(), transform);
            }
        };

        auto stroke = [&] {
            if(owner->stroke().applyPaint(newState)) {
                newState->strokePath(outline.path, owner->strokeData(), transform);
            }
        };

        if(outline.strokeFirst) {
            stroke();
            fill();
        } else {
            fill();
            stroke();
        }
    }

    newState.endGroup(blendInfo);
}

// svgtypes' `FontShorthand`, expanded as usvg's svgtree does: the font
// properties are reset, then the given ones set.
bool expandFontShorthand(std::string_view value, std::vector<std::pair<PropertyID, std::string>>& out)
{
    out.clear();
    auto text = trimmed(value);
    size_t pos = 0;
    auto isIdentChar = [](char c) { return IS_ALPHA(c) || IS_NUM(c) || c == '-' || c == '_'; };
    auto skipSpaces = [&] {
        while(pos < text.size() && IS_WS(text[pos]))
            ++pos;
    };

    auto consumeIdent = [&] {
        auto start = pos;
        while(pos < text.size() && isIdentChar(text[pos]))
            ++pos;
        return text.substr(start, pos - start);
    };

    // svgtypes' `parse_length`: a number, then a unit or `%`.
    auto parseLength = [&] {
        auto start = pos;
        if(pos < text.size() && (text[pos] == '+' || text[pos] == '-'))
            ++pos;
        auto digits = pos;
        while(pos < text.size() && IS_NUM(text[pos]))
            ++pos;
        if(pos < text.size() && text[pos] == '.') {
            ++pos;
            while(pos < text.size() && IS_NUM(text[pos])) {
                ++pos;
            }
        }

        if(pos == digits || (pos == digits + 1 && text[digits] == '.')) {
            pos = start;
            return false;
        }

        if(pos < text.size() && (text[pos] == 'e' || text[pos] == 'E')) {
            auto next = pos + 1;
            if(next < text.size() && (text[next] == '+' || text[next] == '-'))
                ++next;
            if(next < text.size() && IS_NUM(text[next])) {
                pos = next;
                while(pos < text.size() && IS_NUM(text[pos])) {
                    ++pos;
                }
            }
        }

        if(pos < text.size() && text[pos] == '%') {
            ++pos;
        } else {
            static const std::string_view units[] = {"em", "ex", "px", "in", "cm", "mm", "pt", "pc"};
            for(auto unit : units) {
                if(text.substr(pos, 2) == unit) {
                    pos += 2;
                    break;
                }
            }
        }

        return true;
    };

    std::string_view style, variant, weight, stretch;
    skipSpaces();
    auto previous = pos;
    for(int i = 0; i < 4; ++i) {
        auto ident = consumeIdent();
        if(ident == "normal") {
        } else if(ident == "small-caps") {
            variant = ident;
        } else if(ident == "italic" || ident == "oblique") {
            style = ident;
        } else if(ident == "bold" || ident == "bolder" || ident == "lighter"
            || (ident.size() == 3 && ident[0] >= '1' && ident[0] <= '9' && ident[1] == '0' && ident[2] == '0')) {
            weight = ident;
        } else if(ident == "ultra-condensed" || ident == "extra-condensed" || ident == "condensed" || ident == "semi-condensed"
            || ident == "semi-expanded" || ident == "expanded" || ident == "extra-expanded" || ident == "ultra-expanded") {
            stretch = ident;
        } else {
            pos = previous;
            break;
        }

        skipSpaces();
        previous = pos;
    }

    previous = pos;
    if(pos >= text.size())
        return false;
    if(IS_NUM(text[pos])) {
        if(!parseLength())
            return false;
    } else {
        auto size = consumeIdent();
        static const std::string_view names[] = {"xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "larger", "smaller"};
        if(std::find(std::begin(names), std::end(names), size) == std::end(names)) {
            return false;
        }
    }

    auto fontSize = text.substr(previous, pos - previous);
    skipSpaces();
    if(pos >= text.size())
        return false;
    if(text[pos] == '/') {
        ++pos;
        skipSpaces();
        if(!parseLength())
            return false;
        skipSpaces();
    }

    if(pos >= text.size())
        return false;
    auto family = text.substr(pos);

    out.emplace_back(PropertyID::Font_Style, "normal");
    out.emplace_back(PropertyID::Font_Variant, "normal");
    out.emplace_back(PropertyID::Font_Weight, "normal");
    out.emplace_back(PropertyID::Font_Stretch, "normal");
    out.emplace_back(PropertyID::Font_Kerning, "auto");
    if(!stretch.empty())
        out.emplace_back(PropertyID::Font_Stretch, stretch);
    if(!weight.empty())
        out.emplace_back(PropertyID::Font_Weight, weight);
    if(!variant.empty())
        out.emplace_back(PropertyID::Font_Variant, variant);
    if(!style.empty())
        out.emplace_back(PropertyID::Font_Style, style);
    out.emplace_back(PropertyID::Font_Size, fontSize);
    out.emplace_back(PropertyID::Font_Family, family);
    return true;
}

} // namespace lunasvg
