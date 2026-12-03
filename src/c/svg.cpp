// SVG rendering for Transformer.fromSvg: lunasvg (parsing, layout) and
// plutovg (rasterization, text with stb_truetype). The Zig side decides the
// raster size and the background, and converts the premultiplied result.
#include <lunasvg.h>

#include <memory>
#include <new>

using namespace lunasvg;

struct nzi_svg {
    std::unique_ptr<Document> doc;
};

extern "C" nzi_svg* nzi_svg_parse(const char* data, size_t len)
{
    auto doc = Document::loadFromData(data, len);
    if(!doc)
        return nullptr;
    auto* svg = new (std::nothrow) nzi_svg;
    if(!svg)
        return nullptr;
    svg->doc = std::move(doc);
    return svg;
}

// The content's object bounding box, in the root's coordinates. Returns 0
// when there is no content.
extern "C" int nzi_svg_fill_bbox(nzi_svg* svg, float* x, float* y, float* w, float* h)
{
    auto box = svg->doc->fillBoundingBox();
    if(!(box.w > 0.f) && !(box.h > 0.f))
        return 0;
    *x = box.x;
    *y = box.y;
    *w = box.w;
    *h = box.h;
    return 1;
}

extern "C" void nzi_svg_render(nzi_svg* svg, unsigned char* argb, int width, int height, float scale)
{
    // Premultiplied ARGB32 in native byte order (B, G, R, A on little endian).
    Bitmap bitmap(argb, width, height, width * 4);
    svg->doc->render(bitmap, Matrix(scale, 0, 0, scale, 0, 0));
}

extern "C" void nzi_svg_free(nzi_svg* svg)
{
    delete svg;
}
