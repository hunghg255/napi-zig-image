// The font database for SVG text (see svg_fontdb.h): fontdb 0.24's system
// font scan and matching, and the parts of fontconfig-parser 0.5 that
// fontdb reads (directories, includes and generic-family aliases).
#include "svg_fontdb.h"

#include <hb.h>
#include <hb-ot.h>

#include <algorithm>
#include <atomic>
#include <cstdlib>
#include <cstring>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#elif !defined(__wasi__)
#include <dirent.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

namespace nzi {

namespace {

// --- files ----------------------------------------------------------------------

struct DirEntry {
    std::string path;
    bool isFile = false;
    bool isDir = false;
    bool isSymlink = false;
};

#if defined(_WIN32)
std::wstring widen(const std::string& s)
{
    int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), nullptr, 0);
    std::wstring w(n, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), w.data(), n);
    return w;
}

std::string narrow(const wchar_t* w)
{
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, nullptr, 0, nullptr, nullptr);
    if(n <= 1)
        return std::string();
    std::string s(n - 1, '\0');
    WideCharToMultiByte(CP_UTF8, 0, w, -1, s.data(), n, nullptr, nullptr);
    return s;
}

std::vector<DirEntry> listDir(const std::string& dir)
{
    std::vector<DirEntry> out;
    std::string pattern = dir;
    if(!pattern.empty() && pattern.back() != '\\' && pattern.back() != '/')
        pattern += '\\';
    std::string prefix = pattern;
    pattern += '*';
    WIN32_FIND_DATAW data;
    HANDLE h = FindFirstFileW(widen(pattern).c_str(), &data);
    if(h == INVALID_HANDLE_VALUE)
        return out;
    do {
        std::string name = narrow(data.cFileName);
        if(name == "." || name == "..")
            continue;
        DirEntry e;
        e.path = prefix + name;
        e.isSymlink = (data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
        e.isDir = (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
        e.isFile = !e.isDir;
        out.push_back(std::move(e));
    } while(FindNextFileW(h, &data));
    FindClose(h);
    return out;
}

bool mapFile(const std::string& path, const uint8_t** data, size_t* size)
{
    HANDLE file = CreateFileW(widen(path).c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if(file == INVALID_HANDLE_VALUE)
        return false;
    LARGE_INTEGER len;
    if(!GetFileSizeEx(file, &len) || len.QuadPart == 0 || len.QuadPart > 0x7fffffff) {
        CloseHandle(file);
        return false;
    }
    HANDLE mapping = CreateFileMappingW(file, nullptr, PAGE_READONLY, 0, 0, nullptr);
    CloseHandle(file);
    if(!mapping)
        return false;
    void* view = MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, 0);
    CloseHandle(mapping);
    if(!view)
        return false;
    *data = static_cast<const uint8_t*>(view);
    *size = static_cast<size_t>(len.QuadPart);
    return true;
}

bool readTextFile(const std::string& path, std::string& out)
{
    const uint8_t* data;
    size_t size;
    if(!mapFile(path, &data, &size))
        return false;
    out.assign(reinterpret_cast<const char*>(data), size);
    UnmapViewOfFile(data);
    return true;
}

std::string canonical(const std::string& path)
{
    return path;
}
#elif !defined(__wasi__)
std::vector<DirEntry> listDir(const std::string& dir)
{
    std::vector<DirEntry> out;
    DIR* d = opendir(dir.c_str());
    if(!d)
        return out;
    while(struct dirent* ent = readdir(d)) {
        if(std::strcmp(ent->d_name, ".") == 0 || std::strcmp(ent->d_name, "..") == 0)
            continue;
        DirEntry e;
        e.path = dir;
        if(e.path.empty() || e.path.back() != '/')
            e.path += '/';
        e.path += ent->d_name;
        struct stat st;
        if(lstat(e.path.c_str(), &st) != 0)
            continue;
        e.isSymlink = S_ISLNK(st.st_mode);
        e.isFile = S_ISREG(st.st_mode);
        e.isDir = S_ISDIR(st.st_mode);
        out.push_back(std::move(e));
    }
    closedir(d);
    return out;
}

bool mapFile(const std::string& path, const uint8_t** data, size_t* size)
{
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if(fd < 0)
        return false;
    struct stat st;
    if(fstat(fd, &st) != 0 || st.st_size <= 0) {
        close(fd);
        return false;
    }
    void* p = mmap(nullptr, (size_t)st.st_size, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if(p == MAP_FAILED)
        return false;
    *data = static_cast<const uint8_t*>(p);
    *size = (size_t)st.st_size;
    return true;
}

bool readTextFile(const std::string& path, std::string& out)
{
    FILE* f = fopen(path.c_str(), "rb");
    if(!f)
        return false;
    char buf[8192];
    size_t n;
    out.clear();
    while((n = fread(buf, 1, sizeof buf, f)) > 0)
        out.append(buf, n);
    bool ok = !ferror(f);
    fclose(f);
    return ok;
}

std::string canonical(const std::string& path)
{
    char* r = realpath(path.c_str(), nullptr);
    if(!r)
        return std::string();
    std::string s(r);
    free(r);
    return s;
}
#endif

// --- OpenType tables ------------------------------------------------------------

inline uint16_t be16(const uint8_t* p) { return uint16_t(p[0] << 8 | p[1]); }
inline uint32_t be32(const uint8_t* p) { return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3]; }

struct Table {
    const uint8_t* data = nullptr;
    size_t size = 0;
};

// The table `tag` of face `index` (ttf-parser's RawFace).
bool findTable(const uint8_t* data, size_t size, uint32_t index, uint32_t tag, Table& out)
{
    if(size < 12)
        return false;
    size_t offset = 0;
    if(be32(data) == 0x74746366) { // 'ttcf'
        uint32_t count = be32(data + 8);
        if(index >= count || 12 + 4 * (size_t)index + 4 > size)
            return false;
        offset = be32(data + 12 + 4 * index);
    } else if(index != 0) {
        return false;
    }
    if(offset + 12 > size)
        return false;
    uint32_t version = be32(data + offset);
    if(version != 0x00010000 && version != 0x4F54544F && version != 0x74727565 && version != 0x74797031)
        return false;
    uint16_t numTables = be16(data + offset + 4);
    if(offset + 12 + 16 * (size_t)numTables > size)
        return false;
    for(uint16_t i = 0; i < numTables; ++i) {
        const uint8_t* rec = data + offset + 12 + 16 * i;
        if(be32(rec) != tag)
            continue;
        uint32_t off = be32(rec + 8), len = be32(rec + 12);
        if((size_t)off + len > size)
            return false;
        out.data = data + off;
        out.size = len;
        return true;
    }
    return false;
}

uint32_t facesInFile(const uint8_t* data, size_t size)
{
    if(size >= 12 && be32(data) == 0x74746366)
        return be32(data + 8);
    return 1;
}

const uint16_t macRoman[128] = {
    0x00C4, 0x00C5, 0x00C7, 0x00C9, 0x00D1, 0x00D6, 0x00DC, 0x00E1, 0x00E0, 0x00E2, 0x00E4, 0x00E3, 0x00E5, 0x00E7, 0x00E9, 0x00E8,
    0x00EA, 0x00EB, 0x00ED, 0x00EC, 0x00EE, 0x00EF, 0x00F1, 0x00F3, 0x00F2, 0x00F4, 0x00F6, 0x00F5, 0x00FA, 0x00F9, 0x00FB, 0x00FC,
    0x2020, 0x00B0, 0x00A2, 0x00A3, 0x00A7, 0x2022, 0x00B6, 0x00DF, 0x00AE, 0x00A9, 0x2122, 0x00B4, 0x00A8, 0x2260, 0x00C6, 0x00D8,
    0x221E, 0x00B1, 0x2264, 0x2265, 0x00A5, 0x00B5, 0x2202, 0x2211, 0x220F, 0x03C0, 0x222B, 0x00AA, 0x00BA, 0x03A9, 0x00E6, 0x00F8,
    0x00BF, 0x00A1, 0x00AC, 0x221A, 0x0192, 0x2248, 0x2206, 0x00AB, 0x00BB, 0x2026, 0x00A0, 0x00C0, 0x00C3, 0x00D5, 0x0152, 0x0153,
    0x2013, 0x2014, 0x201C, 0x201D, 0x2018, 0x2019, 0x00F7, 0x25CA, 0x00FF, 0x0178, 0x2044, 0x20AC, 0x2039, 0x203A, 0xFB01, 0xFB02,
    0x2021, 0x00B7, 0x201A, 0x201E, 0x2030, 0x00C2, 0x00CA, 0x00C1, 0x00CB, 0x00C8, 0x00CD, 0x00CE, 0x00CF, 0x00CC, 0x00D3, 0x00D4,
    0xF8FF, 0x00D2, 0x00DA, 0x00DB, 0x00D9, 0x0131, 0x02C6, 0x02DC, 0x00AF, 0x02D8, 0x02D9, 0x02DA, 0x00B8, 0x02DD, 0x02DB, 0x02C7,
};

void appendUtf8(std::string& s, uint32_t c)
{
    if(c < 0x80) {
        s += char(c);
    } else if(c < 0x800) {
        s += char(0xC0 | (c >> 6));
        s += char(0x80 | (c & 0x3F));
    } else if(c < 0x10000) {
        s += char(0xE0 | (c >> 12));
        s += char(0x80 | ((c >> 6) & 0x3F));
        s += char(0x80 | (c & 0x3F));
    } else {
        s += char(0xF0 | (c >> 18));
        s += char(0x80 | ((c >> 12) & 0x3F));
        s += char(0x80 | ((c >> 6) & 0x3F));
        s += char(0x80 | (c & 0x3F));
    }
}

struct NameRecord {
    uint16_t platform, encoding, language, nameId;
    const uint8_t* data;
    size_t size;
    bool isUnicode() const { return platform == 0 || (platform == 3 && (encoding == 0 || encoding == 1)); }
    bool isMacRoman() const { return platform == 1 && encoding == 0; }
    bool isEnglishUS() const { return (platform == 3 && language == 0x0409) || (platform == 1 && language == 0); }
};

// String::from_utf16 (fails on unpaired surrogates) or MacRoman.
bool nameToUtf8(const NameRecord& r, std::string& out)
{
    out.clear();
    if(r.isUnicode()) {
        size_t n = r.size / 2;
        for(size_t i = 0; i < n; ++i) {
            uint32_t c = be16(r.data + 2 * i);
            if(c >= 0xD800 && c < 0xDC00) {
                if(i + 1 >= n)
                    return false;
                uint32_t c2 = be16(r.data + 2 * (i + 1));
                if(c2 < 0xDC00 || c2 >= 0xE000)
                    return false;
                c = 0x10000 + ((c - 0xD800) << 10) + (c2 - 0xDC00);
                ++i;
            } else if(c >= 0xDC00 && c < 0xE000) {
                return false;
            }
            appendUtf8(out, c);
        }
        return true;
    }
    if(r.isMacRoman()) {
        for(size_t i = 0; i < r.size; ++i) {
            uint8_t b = r.data[i];
            appendUtf8(out, b < 0x80 ? b : macRoman[b - 0x80]);
        }
        return true;
    }
    return false;
}

std::vector<NameRecord> parseNames(const Table& t)
{
    std::vector<NameRecord> out;
    if(t.size < 6)
        return out;
    uint16_t count = be16(t.data + 2);
    uint16_t storage = be16(t.data + 4);
    if(6 + 12 * (size_t)count > t.size)
        return out;
    for(uint16_t i = 0; i < count; ++i) {
        const uint8_t* p = t.data + 6 + 12 * i;
        NameRecord r;
        r.platform = be16(p);
        r.encoding = be16(p + 2);
        r.language = be16(p + 4);
        r.nameId = be16(p + 6);
        size_t len = be16(p + 8), off = be16(p + 10);
        if((size_t)storage + off + len > t.size)
            continue;
        r.data = t.data + storage + off;
        r.size = len;
        out.push_back(r);
    }
    return out;
}

void collectFamilies(uint16_t nameId, const std::vector<NameRecord>& names, std::vector<std::pair<std::string, bool>>& families)
{
    std::string s;
    for(const auto& r : names) {
        if(r.nameId == nameId && r.isUnicode() && nameToUtf8(r, s))
            families.emplace_back(s, r.isEnglishUS());
    }
    bool hasEnglish = false;
    for(const auto& f : families)
        hasEnglish |= f.second;
    if(!hasEnglish) {
        for(const auto& r : names) {
            if(r.nameId == nameId && r.isMacRoman() && nameToUtf8(r, s)) {
                families.emplace_back(s, r.isEnglishUS());
                break;
            }
        }
    }
}

// fontdb's `parse_face_info`.
bool parseFaceInfo(const uint8_t* data, size_t size, uint32_t index, FaceInfo& info)
{
    Table name;
    if(!findTable(data, size, index, 0x6E616D65, name)) // 'name'
        return false;
    auto names = parseNames(name);
    collectFamilies(16, names, info.families);
    if(info.families.empty())
        collectFamilies(1, names, info.families);
    if(info.families.size() > 1) {
        for(size_t i = 1; i < info.families.size(); ++i) {
            if(info.families[i].second) {
                std::swap(info.families[0], info.families[i]);
                break;
            }
        }
    }
    if(info.families.empty())
        return false;
    // A PostScript name is required.
    bool hasPostScript = false;
    std::string s;
    for(const auto& r : names) {
        if(r.nameId == 6 && (r.isUnicode() || r.isMacRoman())) {
            hasPostScript = nameToUtf8(r, s);
            break;
        }
    }
    if(!hasPostScript)
        return false;

    Table os2;
    if(findTable(data, size, index, 0x4F532F32, os2) && os2.size >= 78) { // 'OS/2'
        uint16_t version = be16(os2.data);
        uint16_t weight = be16(os2.data + 4);
        uint16_t width = be16(os2.data + 6);
        uint16_t selection = be16(os2.data + 62);
        if(selection & 1)
            info.style = FontStyle::Italic;
        else if(version >= 4 && (selection & (1 << 9)))
            info.style = FontStyle::Oblique;
        info.weight = weight;
        static const FontStretch widths[] = {50, 62, 75, 87, 100, 112, 125, 150, 200};
        info.stretch = width >= 1 && width <= 9 ? widths[width - 1] : StretchNormal;
    }
    Table post;
    if(findTable(data, size, index, 0x706F7374, post)) { // 'post'
        if(post.size >= 16)
            info.monospaced = be32(post.data + 12) != 0;
        bool italic = post.size >= 8 && be32(post.data + 4) != 0;
        if(info.style == FontStyle::Normal && italic)
            info.style = FontStyle::Italic;
    }
    return true;
}

// --- fontconfig -------------------------------------------------------------------

// Just enough XML for fontconfig files: elements, attributes and text.
struct XmlNode {
    std::string name;
    std::vector<std::pair<std::string, std::string>> attrs;
    std::vector<XmlNode> children;
    std::string text; // the first text child
    bool hasText = false;
    const std::string* attr(const char* n) const
    {
        for(const auto& a : attrs)
            if(a.first == n)
                return &a.second;
        return nullptr;
    }
};

struct XmlParser {
    const std::string& s;
    size_t pos = 0;
    bool ok = true;

    std::string decode(size_t start, size_t end)
    {
        std::string out;
        for(size_t i = start; i < end; ++i) {
            if(s[i] != '&') {
                out += s[i];
                continue;
            }
            size_t semi = s.find(';', i);
            if(semi == std::string::npos || semi > end) {
                out += s[i];
                continue;
            }
            std::string ent = s.substr(i + 1, semi - i - 1);
            if(ent == "amp") out += '&';
            else if(ent == "lt") out += '<';
            else if(ent == "gt") out += '>';
            else if(ent == "quot") out += '"';
            else if(ent == "apos") out += '\'';
            else if(!ent.empty() && ent[0] == '#') {
                uint32_t c = ent.size() > 1 && (ent[1] == 'x' || ent[1] == 'X') ? (uint32_t)strtoul(ent.c_str() + 2, nullptr, 16) : (uint32_t)strtoul(ent.c_str() + 1, nullptr, 10);
                appendUtf8(out, c);
            } else {
                out += s.substr(i, semi - i + 1);
            }
            i = semi;
        }
        return out;
    }

    void skipMisc()
    {
        while(pos < s.size()) {
            if(s.compare(pos, 4, "<!--") == 0) {
                size_t e = s.find("-->", pos + 4);
                pos = e == std::string::npos ? s.size() : e + 3;
            } else if(s.compare(pos, 2, "<?") == 0) {
                size_t e = s.find("?>", pos + 2);
                pos = e == std::string::npos ? s.size() : e + 2;
            } else if(s.compare(pos, 9, "<!DOCTYPE") == 0) {
                int depth = 0;
                while(pos < s.size()) {
                    char c = s[pos++];
                    if(c == '[') depth++;
                    else if(c == ']') depth--;
                    else if(c == '>' && depth <= 0) break;
                }
            } else if(pos < s.size() && (s[pos] == ' ' || s[pos] == '\t' || s[pos] == '\n' || s[pos] == '\r')) {
                ++pos;
            } else {
                break;
            }
        }
    }

    static bool isNameChar(char c) { return c != ' ' && c != '\t' && c != '\n' && c != '\r' && c != '>' && c != '/' && c != '='; }

    bool element(XmlNode& node)
    {
        if(pos >= s.size() || s[pos] != '<')
            return false;
        ++pos;
        size_t start = pos;
        while(pos < s.size() && isNameChar(s[pos]))
            ++pos;
        node.name = s.substr(start, pos - start);
        while(true) {
            while(pos < s.size() && (s[pos] == ' ' || s[pos] == '\t' || s[pos] == '\n' || s[pos] == '\r'))
                ++pos;
            if(pos >= s.size())
                return false;
            if(s[pos] == '/') {
                pos += 2;
                return true;
            }
            if(s[pos] == '>') {
                ++pos;
                break;
            }
            size_t ns = pos;
            while(pos < s.size() && isNameChar(s[pos]))
                ++pos;
            std::string an = s.substr(ns, pos - ns);
            while(pos < s.size() && s[pos] != '=')
                ++pos;
            ++pos;
            while(pos < s.size() && s[pos] != '"' && s[pos] != '\'')
                ++pos;
            if(pos >= s.size())
                return false;
            char q = s[pos++];
            size_t vs = pos;
            while(pos < s.size() && s[pos] != q)
                ++pos;
            node.attrs.emplace_back(an, decode(vs, pos));
            ++pos;
        }
        // Content.
        while(pos < s.size()) {
            if(s.compare(pos, 2, "</") == 0) {
                size_t e = s.find('>', pos);
                pos = e == std::string::npos ? s.size() : e + 1;
                return true;
            }
            if(s.compare(pos, 4, "<!--") == 0 || s.compare(pos, 2, "<?") == 0) {
                skipMisc();
                continue;
            }
            if(s.compare(pos, 9, "<![CDATA[") == 0) {
                size_t e = s.find("]]>", pos);
                if(e == std::string::npos)
                    return false;
                if(!node.hasText) {
                    node.text = s.substr(pos + 9, e - pos - 9);
                    node.hasText = true;
                }
                pos = e + 3;
                continue;
            }
            if(s[pos] == '<') {
                node.children.emplace_back();
                if(!element(node.children.back()))
                    return false;
                continue;
            }
            size_t ts = pos;
            while(pos < s.size() && s[pos] != '<')
                ++pos;
            if(!node.hasText) {
                node.text = decode(ts, pos);
                node.hasText = true;
            }
        }
        return false;
    }
};

std::string getEnv(const char* name)
{
    const char* v = getenv(name);
    return v ? std::string(v) : std::string();
}

bool hasEnv(const char* name) { return getenv(name) != nullptr; }

std::string joinPath(const std::string& a, const std::string& b)
{
    if(a.empty())
        return b;
    if(a.back() == '/')
        return a + b;
    return a + "/" + b;
}

std::string expandTilde(const std::string& p)
{
    if(p == "~" || p.compare(0, 2, "~/") == 0) {
        std::string home = hasEnv("HOME") ? getEnv("HOME") : std::string("/");
        if(p.size() <= 2)
            return home;
        return joinPath(home, p.substr(2));
    }
    return p;
}

std::string parentDir(const std::string& p)
{
    size_t i = p.rfind('/');
    if(i == std::string::npos)
        return std::string();
    return p.substr(0, i);
}

struct Fontconfig {
    std::vector<std::string> configFiles;
    std::vector<std::string> dirs;
    std::vector<std::pair<std::string, std::string>> aliases; // (alias, first family)

    // `calculate_path`: `kind` 0 = dir/cachedir (cwd), 1 = include (config).
    static std::string calculatePath(const XmlNode& n, const std::string& configFile, bool isInclude)
    {
        std::string text = n.hasText ? n.text : std::string();
        std::string expanded = expandTilde(text);
        if(!expanded.empty() && expanded[0] == '/')
            return expanded;
        const std::string* prefix = n.attr("prefix");
        std::string p = prefix ? *prefix : std::string("default");
        if(p == "xdg") {
            const char* env = isInclude ? "XDG_CONFIG_HOME" : "XDG_DATA_HOME";
            std::string base = hasEnv(env) ? getEnv(env) : std::string(isInclude ? "~/.config" : "~/.local/share");
            return joinPath(expandTilde(base), expanded);
        }
        if(p == "relative") {
            std::string parent = parentDir(configFile);
            return joinPath(parent.empty() ? std::string(".") : parent, expanded);
        }
        if(p == "cwd" || !isInclude)
            return joinPath(".", expanded);
        return joinPath("/etc/fonts", expanded);
    }

    bool merge(const std::string& path)
    {
#if defined(_WIN32) || defined(__wasi__)
        (void)path;
        return false;
#else
        std::string canon = canonical(path);
        if(canon.empty())
            return false;
        for(const auto& f : configFiles)
            if(f == canon)
                return true;
        configFiles.push_back(canon);
        std::string text;
        if(!readTextFile(path, text))
            return false;
        XmlParser parser{text};
        parser.skipMisc();
        XmlNode root;
        if(!parser.element(root))
            return false;
        if(root.name != "fontconfig")
            return false;
        for(const auto& child : root.children) {
            if(child.name == "alias") {
                std::string alias;
                std::vector<std::string> prefer, accept, def;
                for(const auto& c : child.children) {
                    std::vector<std::string>* list = nullptr;
                    if(c.name == "family") {
                        if(c.hasText)
                            alias = c.text;
                        continue;
                    }
                    if(c.name == "prefer") list = &prefer;
                    else if(c.name == "accept") list = &accept;
                    else if(c.name == "default") list = &def;
                    if(!list)
                        continue;
                    for(const auto& f : c.children)
                        if(f.name == "family" && f.hasText)
                            list->push_back(f.text);
                }
                const std::string* name = !prefer.empty() ? &prefer[0] : !accept.empty() ? &accept[0] : !def.empty() ? &def[0] : nullptr;
                if(name)
                    aliases.emplace_back(alias, *name);
            } else if(child.name == "dir") {
                dirs.push_back(calculatePath(child, path, false));
            } else if(child.name == "reset-dirs") {
                dirs.clear();
            } else if(child.name == "include") {
                include(calculatePath(child, path, true));
            }
        }
        return true;
#endif
    }

    void include(const std::string& path)
    {
#if !defined(_WIN32) && !defined(__wasi__)
        struct stat st;
        if(stat(path.c_str(), &st) != 0)
            return;
        if(S_ISREG(st.st_mode)) {
            merge(path);
        } else if(S_ISDIR(st.st_mode)) {
            std::vector<std::string> files;
            for(const auto& e : listDir(path))
                if(e.isFile || e.isSymlink)
                    files.push_back(e.path);
            std::sort(files.begin(), files.end());
            for(const auto& f : files)
                merge(f);
        }
#else
        (void)path;
#endif
    }
};

std::atomic_flag g_lock = ATOMIC_FLAG_INIT;

struct SpinLock {
    SpinLock() { while(g_lock.test_and_set(std::memory_order_acquire)) {} }
    ~SpinLock() { g_lock.clear(std::memory_order_release); }
};

} // namespace

FontDB& FontDB::system()
{
    static FontDB* db = [] {
        auto* d = new FontDB;
        d->loadSystemFonts();
        return d;
    }();
    return *db;
}

void FontDB::loadFile(const std::string& path)
{
#if !defined(__wasi__)
    const uint8_t* data;
    size_t size;
    if(!mapFile(path, &data, &size))
        return;
    size_t fileIndex = m_files.size();
    bool used = false;
    uint32_t n = facesInFile(data, size);
    for(uint32_t i = 0; i < n; ++i) {
        FaceInfo info;
        info.file = fileIndex;
        info.index = i;
        if(parseFaceInfo(data, size, i, info)) {
            m_faces.push_back(std::move(info));
            used = true;
        }
    }
    if(used) {
        m_files.push_back({data, size});
    } else {
#if defined(_WIN32)
        UnmapViewOfFile(data);
#else
        munmap(const_cast<uint8_t*>(data), size);
#endif
    }
#else
    (void)path;
#endif
}

static bool hasFontExtension(const std::string& path)
{
    size_t dot = path.rfind('.');
    size_t slash = path.find_last_of("/\\");
    if(dot == std::string::npos || (slash != std::string::npos && dot < slash))
        return false;
    std::string ext = path.substr(dot + 1);
    static const char* exts[] = {"ttf", "ttc", "TTF", "TTC", "otf", "otc", "OTF", "OTC"};
    for(const char* e : exts)
        if(ext == e)
            return true;
    return false;
}

// `load_fonts_dir_impl`, with its handling of symbolic links (`canonicalize`).
void FontDB::loadDir(const std::string& path, std::vector<std::string>& seen, int depth)
{
#if !defined(__wasi__)
    if(depth > 64)
        return;
    for(auto& e : listDir(path)) {
        std::string p = e.path;
        bool isFile = e.isFile, isDir = e.isDir;
        if(!e.isSymlink) {
            if(!seen.empty()) {
                if(std::find(seen.begin(), seen.end(), p) != seen.end())
                    continue;
                seen.push_back(p);
            }
        } else {
#if defined(_WIN32)
            continue;
#else
            struct stat st;
            if(stat(p.c_str(), &st) != 0)
                continue;
            std::string canon = canonical(p);
            if(canon.empty())
                continue;
            if(seen.empty())
                seen.push_back(std::string()); // mark as in use
            if(std::find(seen.begin(), seen.end(), canon) != seen.end())
                continue;
            seen.push_back(canon);
            p = canon;
            isFile = S_ISREG(st.st_mode);
            isDir = S_ISDIR(st.st_mode);
#endif
        }
        if(isFile) {
            if(hasFontExtension(p))
                loadFile(p);
        } else if(isDir) {
            loadDir(p, seen, depth + 1);
        }
    }
#else
    (void)path;
    (void)seen;
    (void)depth;
#endif
}

bool FontDB::loadFontconfig()
{
#if defined(_WIN32) || defined(__wasi__) || defined(__APPLE__)
    return false;
#else
    Fontconfig fc;
    if(hasEnv("FONTCONFIG_FILE")) {
        fc.merge(getEnv("FONTCONFIG_FILE"));
    } else {
        std::string xdg;
        bool haveXdg = true;
        if(hasEnv("XDG_CONFIG_HOME"))
            xdg = getEnv("XDG_CONFIG_HOME");
        else if(hasEnv("HOME"))
            xdg = joinPath(getEnv("HOME"), ".config");
        else
            haveXdg = false;
        bool readGlobal = !haveXdg || !fc.merge(joinPath(xdg, "fontconfig/fonts.conf"));
        if(readGlobal)
            fc.merge("/etc/fonts/local.conf");
        fc.merge("/etc/fonts/fonts.conf");
    }
    for(const auto& a : fc.aliases) {
        std::string alias = a.first;
        for(auto& c : alias)
            if(c >= 'A' && c <= 'Z')
                c = char(c - 'A' + 'a');
        if(alias == "serif") m_serif = a.second;
        else if(alias == "sans-serif" || alias == "sans serif") m_sansSerif = a.second;
        else if(alias == "monospace") m_monospace = a.second;
        else if(alias == "cursive") m_cursive = a.second;
        else if(alias == "fantasy") m_fantasy = a.second;
    }
    if(fc.dirs.empty())
        return false;
    std::vector<std::string> seen;
    for(const auto& d : fc.dirs)
        loadDir(d, seen, 0);
    return true;
#endif
}

void FontDB::loadSystemFonts()
{
#if defined(__wasi__)
    return;
#elif defined(_WIN32)
    std::vector<std::string> seen;
    if(hasEnv("SYSTEMROOT"))
        loadDir(getEnv("SYSTEMROOT") + "\\Fonts", seen, 0);
    else
        loadDir("C:\\Windows\\Fonts\\", seen, 0);
    if(hasEnv("USERPROFILE")) {
        std::string home = getEnv("USERPROFILE");
        loadDir(home + "\\AppData\\Local\\Microsoft\\Windows\\Fonts", seen, 0);
        loadDir(home + "\\AppData\\Roaming\\Microsoft\\Windows\\Fonts", seen, 0);
    }
#elif defined(__APPLE__)
    std::vector<std::string> seen;
    loadDir("/Library/Fonts", seen, 0);
    loadDir("/System/Library/Fonts", seen, 0);
    for(const auto& e : listDir("/System/Library/AssetsV2")) {
        size_t slash = e.path.rfind('/');
        if(e.path.compare(slash + 1, 26, "com_apple_MobileAsset_Font") == 0)
            loadDir(e.path, seen, 0);
    }
    loadDir("/Network/Library/Fonts", seen, 0);
    if(hasEnv("HOME"))
        loadDir(joinPath(getEnv("HOME"), "Library/Fonts"), seen, 0);
#else
    if(!loadFontconfig()) {
        std::vector<std::string> seen;
        loadDir("/usr/share/fonts/", seen, 0);
        loadDir("/usr/local/share/fonts/", seen, 0);
        if(hasEnv("HOME")) {
            std::string home = getEnv("HOME");
            loadDir(joinPath(home, ".fonts"), seen, 0);
            loadDir(joinPath(home, ".local/share/fonts"), seen, 0);
        }
    }
#endif
    m_loaded.resize(m_faces.size());
}

const std::string& FontDB::familyName(const FamilyName& family) const
{
    switch(family.generic) {
    case GenericFamily::Serif: return m_serif;
    case GenericFamily::SansSerif: return m_sansSerif;
    case GenericFamily::Cursive: return m_cursive;
    case GenericFamily::Fantasy: return m_fantasy;
    case GenericFamily::Monospace: return m_monospace;
    default: return family.name;
    }
}

// fontdb's `find_best_match` (CSS Fonts 3, 5.2 step 4).
static int findBestMatch(const std::vector<const FaceInfo*>& c, const FontQuery& q)
{
    std::vector<size_t> set;
    for(size_t i = 0; i < c.size(); ++i)
        set.push_back(i);
    // Stretch.
    FontStretch stretch = q.stretch;
    bool exact = false;
    for(size_t i : set)
        exact |= c[i]->stretch == q.stretch;
    if(!exact) {
        int best = -1, bestDist = 0;
        if(q.stretch <= StretchNormal) {
            for(size_t i : set)
                if(c[i]->stretch < q.stretch) {
                    int d = q.stretch - c[i]->stretch;
                    if(best < 0 || d < bestDist) best = (int)i, bestDist = d;
                }
            if(best < 0)
                for(size_t i : set) {
                    int d = (int)c[i]->stretch - q.stretch; // (wrapping in u16 in fontdb; only wider remain)
                    if(best < 0 || d < bestDist) best = (int)i, bestDist = d;
                }
        } else {
            for(size_t i : set)
                if(c[i]->stretch > q.stretch) {
                    int d = c[i]->stretch - q.stretch;
                    if(best < 0 || d < bestDist) best = (int)i, bestDist = d;
                }
            if(best < 0)
                for(size_t i : set) {
                    int d = q.stretch - (int)c[i]->stretch;
                    if(best < 0 || d < bestDist) best = (int)i, bestDist = d;
                }
        }
        if(best < 0)
            return -1;
        stretch = c[best]->stretch;
    }
    set.erase(std::remove_if(set.begin(), set.end(), [&](size_t i) { return c[i]->stretch != stretch; }), set.end());

    // Style.
    FontStyle prefs[3];
    switch(q.style) {
    case FontStyle::Italic: prefs[0] = FontStyle::Italic, prefs[1] = FontStyle::Oblique, prefs[2] = FontStyle::Normal; break;
    case FontStyle::Oblique: prefs[0] = FontStyle::Oblique, prefs[1] = FontStyle::Italic, prefs[2] = FontStyle::Normal; break;
    default: prefs[0] = FontStyle::Normal, prefs[1] = FontStyle::Oblique, prefs[2] = FontStyle::Italic; break;
    }
    int styleIndex = -1;
    for(int k = 0; k < 3 && styleIndex < 0; ++k)
        for(size_t i : set)
            if(c[i]->style == prefs[k]) {
                styleIndex = k;
                break;
            }
    if(styleIndex < 0)
        return -1;
    FontStyle style = prefs[styleIndex];
    set.erase(std::remove_if(set.begin(), set.end(), [&](size_t i) { return c[i]->style != style; }), set.end());

    // Weight.
    int w = q.weight;
    auto any = [&](int weight) {
        for(size_t i : set)
            if(c[i]->weight == weight)
                return true;
        return false;
    };
    int matching;
    if(any(w)) {
        matching = w;
    } else if(w >= 400 && w < 450 && any(500)) {
        matching = 500;
    } else if(w >= 450 && w <= 500 && any(400)) {
        matching = 400;
    } else if(w <= 500) {
        int best = -1, bestDist = 0;
        for(size_t i : set)
            if(c[i]->weight <= w) {
                int d = w - c[i]->weight;
                if(best < 0 || d < bestDist) best = (int)i, bestDist = d;
            }
        if(best < 0)
            for(size_t i : set) {
                int d = c[i]->weight - w;
                if(best < 0 || d < bestDist) best = (int)i, bestDist = d;
            }
        if(best < 0)
            return -1;
        matching = c[best]->weight;
    } else {
        int best = -1, bestDist = 0;
        for(size_t i : set)
            if(c[i]->weight >= w) {
                int d = c[i]->weight - w;
                if(best < 0 || d < bestDist) best = (int)i, bestDist = d;
            }
        if(best < 0)
            for(size_t i : set) {
                int d = w - c[i]->weight;
                if(best < 0 || d < bestDist) best = (int)i, bestDist = d;
            }
        if(best < 0)
            return -1;
        matching = c[best]->weight;
    }
    for(size_t i : set)
        if(c[i]->weight == matching)
            return (int)i;
    return -1;
}

int FontDB::query(const FontQuery& q) const
{
    for(const auto& family : *q.families) {
        const std::string& name = familyName(family);
        std::vector<const FaceInfo*> candidates;
        std::vector<size_t> ids;
        for(size_t i = 0; i < m_faces.size(); ++i) {
            for(const auto& f : m_faces[i].families) {
                if(f.first == name) {
                    candidates.push_back(&m_faces[i]);
                    ids.push_back(i);
                    break;
                }
            }
        }
        if(!candidates.empty()) {
            int index = findBestMatch(candidates, q);
            if(index >= 0)
                return (int)ids[index];
        }
    }
    return -1;
}

hb_face_t* FontDB::hbFace(size_t id)
{
    if(id >= m_faces.size())
        return nullptr;
    SpinLock lock;
    auto& l = m_loaded[id];
    if(!l.tried) {
        l.tried = true;
        const auto& file = m_files[m_faces[id].file];
        hb_blob_t* blob = hb_blob_create(reinterpret_cast<const char*>(file.data), (unsigned)file.size, HB_MEMORY_MODE_READONLY, nullptr, nullptr);
        hb_face_t* face = hb_face_create(blob, m_faces[id].index);
        hb_blob_destroy(blob);
        if(face == hb_face_get_empty()) {
            hb_face_destroy(face);
        } else {
            hb_face_make_immutable(face);
            l.face = face;
            l.font = hb_font_create(face);
            hb_font_make_immutable(l.font);
        }
    }
    return l.face;
}

bool FontDB::hasChar(size_t id, uint32_t codepoint)
{
    if(!hbFace(id))
        return false;
    hb_codepoint_t glyph;
    return hb_font_get_nominal_glyph(m_loaded[id].font, codepoint, &glyph);
}

void FontDB::loadDirectory(const std::string& path)
{
    std::vector<std::string> seen;
    loadDir(path, seen, 0);
    m_loaded.resize(m_faces.size());
}

} // namespace nzi
