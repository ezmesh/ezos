#pragma once

// Glyph lookup and text measurement for the anti-aliased bitmap fonts.
// Kept free of LovyanGFX so the host tests (tools/tests/) can compile it
// against the generated font headers. Drawing lives in aa_font.cpp and walks
// text with the same forEachGlyph() used here for measuring, so measured and
// drawn widths cannot drift apart.

#include <cstddef>
#include <cstdint>
#include <cstring>

#include "../util/font_charset.h"

namespace aa_font {

struct Glyph {
    uint8_t  w;
    uint8_t  h;
    int8_t   xo;
    int8_t   yo;
    uint16_t adv;   // Q8.8 pixels, see tools/gen_aa_font.py
    uint16_t off;
} __attribute__((packed));

// Common view over a generated font header (src/fonts/InterAA*.h). The
// generated Glyph layout matches the struct above byte for byte, so the
// arrays are reinterpret_cast into this view and one renderer drives all
// sizes.
//
// glyphs[] holds the dense run first..last (ASCII), followed by the extra
// glyphs in the same order as ext_cp[] (sorted ascending, for binary search).
struct Font {
    const uint8_t*  alpha;
    const Glyph*    glyphs;
    const uint16_t* ext_cp;
    uint16_t        ext_count;
    uint8_t         first;
    uint8_t         last;
    uint8_t         ascent;
    uint8_t         y_advance;
};

// Glyph for codepoint cp, or nullptr when the font has none.
inline const Glyph* findGlyph(const Font& f, uint32_t cp) {
    if (cp >= f.first && cp <= f.last) return &f.glyphs[cp - f.first];
    if (cp > 0xFFFF || f.ext_count == 0) return nullptr;
    size_t lo = 0, hi = f.ext_count;
    while (lo < hi) {
        const size_t mid = (lo + hi) / 2;
        if (f.ext_cp[mid] < cp) lo = mid + 1; else hi = mid;
    }
    if (lo < f.ext_count && f.ext_cp[lo] == cp) {
        return &f.glyphs[(f.last - f.first + 1) + lo];
    }
    return nullptr;
}

// Decode `text` as UTF-8 and call fn(const Glyph&, int pen_q8) for every
// codepoint the font covers, with the pen position in Q8.8 pixels relative
// to the start of the string. Malformed bytes and codepoints without a
// glyph are skipped and take no space. Returns the total advance in Q8.8.
template <typename Fn>
inline int forEachGlyph(const char* text, const Font& f, Fn fn) {
    if (!text) return 0;
    const size_t len = std::strlen(text);
    int pen_q8 = 0;
    size_t i = 0;
    while (i < len) {
        const uint32_t cp = font_charset::decodeUtf8(text, len, i);
        if (cp == font_charset::kInvalid) continue;
        const Glyph* g = findGlyph(f, cp);
        if (!g) continue;
        fn(*g, pen_q8);
        pen_q8 += g->adv;
    }
    return pen_q8;
}

// Width of `text` in whole pixels.
inline int textWidth(const char* text, const Font& f) {
    const int w_q8 = forEachGlyph(text, f, [](const Glyph&, int) {});
    return (w_q8 + 128) >> 8;
}

}  // namespace aa_font
