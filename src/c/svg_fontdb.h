// The font database for SVG text: a port of fontdb 0.24 (the system font
// scan, fontconfig's directories and generic-family aliases on Linux, and
// the CSS font matching of `query`), with faces opened through HarfBuzz.
// Used by svg_textlayout.cpp.
#ifndef NZI_SVG_FONTDB_H
#define NZI_SVG_FONTDB_H

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

struct hb_face_t;
struct hb_font_t;

namespace nzi {

enum class FontStyle : uint8_t { Normal, Italic, Oblique };

// fontdb::Stretch, as its CSS percentage (`to_number`).
using FontStretch = uint16_t;
constexpr FontStretch StretchNormal = 100;

enum class GenericFamily : uint8_t { None, Serif, SansSerif, Cursive, Fantasy, Monospace };

struct FamilyName {
    GenericFamily generic = GenericFamily::None;
    std::string name; // when generic is None
    bool operator==(const FamilyName& o) const { return generic == o.generic && name == o.name; }
};

struct FaceInfo {
    size_t file = 0;    // index into the mapped files
    uint32_t index = 0; // face index in a collection
    std::vector<std::pair<std::string, bool>> families; // (name, is English (US))
    FontStyle style = FontStyle::Normal;
    uint16_t weight = 400;
    FontStretch stretch = StretchNormal;
    bool monospaced = false;
};

struct FontQuery {
    const std::vector<FamilyName>* families = nullptr;
    uint16_t weight = 400;
    FontStretch stretch = StretchNormal;
    FontStyle style = FontStyle::Normal;
};

class FontDB {
public:
    // The process-wide database of the system fonts (loaded on first use).
    static FontDB& system();

    size_t size() const { return m_faces.size(); }
    const FaceInfo& face(size_t id) const { return m_faces[id]; }

    // fontdb::Database::query. Returns -1 when nothing matches.
    int query(const FontQuery& query) const;
    const std::string& familyName(const FamilyName& family) const;

    // The face as a HarfBuzz face (loaded once, shared, thread-safe), or null.
    hb_face_t* hbFace(size_t id);
    bool hasChar(size_t id, uint32_t codepoint);

    // For tests: (re)loads the database from one directory.
    void loadDirectory(const std::string& path);

private:
    FontDB() = default;
    void loadSystemFonts();
    void loadDir(const std::string& path, std::vector<std::string>& seen, int depth);
    void loadFile(const std::string& path);
    bool loadFontconfig();
    struct File {
        const uint8_t* data = nullptr;
        size_t size = 0;
    };
    struct Loaded {
        hb_face_t* face = nullptr;
        hb_font_t* font = nullptr; // for character lookups
        bool tried = false;
    };
    std::vector<File> m_files;
    std::vector<FaceInfo> m_faces;
    std::vector<Loaded> m_loaded;
    std::string m_serif = "Times New Roman";
    std::string m_sansSerif = "Arial";
    std::string m_cursive = "Comic Sans MS";
#if defined(__APPLE__)
    std::string m_fantasy = "Papyrus";
#else
    std::string m_fantasy = "Impact";
#endif
    std::string m_monospace = "Courier New";
};

} // namespace nzi

#endif
