// UTF-8 segmentation for text that mixes bitmap-font runs and emoji.
//
// Display::drawText and Display::textWidth both walk a string with
// emoji_text::next(), so drawing and measuring always agree. A string is
// split into three kinds of segment:
//
//   Text   bytes the current text font draws (passed to LovyanGFX as is).
//   Emoji  one emoji cluster, drawn as a single square glyph. A cluster is
//          a base emoji plus anything that only modifies it: U+FE0E/FE0F
//          variation selectors, U+1F3FB..1F3FF skin tones, U+20E3 keycap,
//          tag characters U+E0020..E007F, and ZWJ (U+200D) joins. ZWJ
//          sequences (family, "woman technologist") and skin-tone variants
//          therefore draw as their base emoji. Two regional indicators
//          form a flag cluster (cp == kFlagCluster).
//   Skip   a stray modifier with no emoji in front of it (e.g. the U+FE0F
//          U+20E3 of a "1" keycap, whose "1" is drawn as text). Zero width.
//
// Pure code, no hardware headers: built by the host tests and fuzzers.
#pragma once

#include <stddef.h>
#include <stdint.h>

namespace emoji_text {

// Base codepoint reported for a regional-indicator pair (country flag).
constexpr uint32_t kFlagCluster = 0x1F1E6 | 0x80000000u;

enum class Kind : uint8_t { Text, Emoji, Skip };

struct Segment {
    Kind kind;
    size_t start;   // byte offset into the string
    size_t len;     // byte length (> 0)
    uint32_t cp;    // Emoji: base codepoint (or kFlagCluster); else 0
};

// Callback: does the active text font have a glyph for `cp`? A font glyph
// always wins over an emoji glyph (Ark Pixel's arrows, Cozette's check
// mark), so text that rendered before keeps rendering the same way.
typedef bool (*FontHasFn)(uint32_t cp, void* ctx);

// Decode one UTF-8 scalar from s[0..n). Returns the byte length (>= 1
// when n > 0) and stores the codepoint, or U+FFFD with length 1 for an
// invalid, overlong, surrogate or truncated sequence. Inline (as are the
// predicates below) so the Node Store codec can use them without linking
// the glyph table.
inline size_t decode(const char* s, size_t n, uint32_t* cp) {
    const uint8_t* p = reinterpret_cast<const uint8_t*>(s);
    if (n == 0) { *cp = 0xFFFD; return 0; }
    uint8_t b = p[0];
    if (b < 0x80) { *cp = b; return 1; }
    size_t len;
    uint32_t v, min;
    if (b >= 0xC2 && b <= 0xDF)      { len = 2; v = b & 0x1F; min = 0x80; }
    else if (b >= 0xE0 && b <= 0xEF) { len = 3; v = b & 0x0F; min = 0x800; }
    else if (b >= 0xF0 && b <= 0xF4) { len = 4; v = b & 0x07; min = 0x10000; }
    else { *cp = 0xFFFD; return 1; }
    if (n < len) { *cp = 0xFFFD; return 1; }
    for (size_t i = 1; i < len; i++) {
        if ((p[i] & 0xC0) != 0x80) { *cp = 0xFFFD; return 1; }
        v = (v << 6) | (p[i] & 0x3F);
    }
    if (v < min || v > 0x10FFFF || (v >= 0xD800 && v <= 0xDFFF)) {
        *cp = 0xFFFD; return 1;
    }
    *cp = v;
    return len;
}

// Codepoints that only modify a preceding emoji (see the file comment).
inline bool isModifier(uint32_t cp) {
    return cp == 0xFE0E || cp == 0xFE0F || cp == 0x200D || cp == 0x20E3 ||
           (cp >= 0x1F3FB && cp <= 0x1F3FF) || (cp >= 0xE0020 && cp <= 0xE007F);
}

inline bool isRegionalIndicator(uint32_t cp) {
    return cp >= 0x1F1E6 && cp <= 0x1F1FF;
}

// Blocks that hold emoji. A codepoint here that the font lacks draws as an
// emoji glyph, or as the placeholder when the table has none, instead of
// falling through to the text font (which would draw nothing).
inline bool isEmojiRange(uint32_t cp) {
    return (cp >= 0x1F000 && cp <= 0x1FAFF) ||   // pictographs, emoticons, transport, ...
           (cp >= 0x2600 && cp <= 0x27BF) ||     // misc symbols, dingbats
           (cp >= 0x2300 && cp <= 0x23FF) ||     // misc technical (watch, hourglass)
           (cp >= 0x2B00 && cp <= 0x2BFF) ||     // arrows / shapes (star, squares)
           (cp >= 0x25A0 && cp <= 0x25FF) ||     // geometric shapes (play, squares)
           cp == 0x203C || cp == 0x2049 || cp == 0x2122 || cp == 0x2139 ||
           cp == 0x24C2 || cp == 0x3030 || cp == 0x303D || cp == 0x3297 || cp == 0x3299;
}

// True when `cp` starts an emoji cluster under the current font.
bool isEmojiBase(uint32_t cp, FontHasFn fontHas, void* ctx);

// Read the segment starting at byte `pos` (< n). Text segments stop at the
// next emoji or modifier; they are never empty.
Segment next(const char* s, size_t n, size_t pos, FontHasFn fontHas, void* ctx);

// Count emoji clusters when `s` is nothing but emoji and ASCII whitespace;
// returns 0 when it contains any other text (or no emoji at all). Used to
// draw emoji-only chat messages at 2x / 3x.
int emojiOnlyCount(const char* s, size_t n, FontHasFn fontHas, void* ctx);

// Total width of `s`: text segments measured by `textWidth` (called with a
// NUL-free byte range), emoji clusters `emojiAdvance` pixels each.
typedef int (*TextWidthFn)(const char* s, size_t len, void* ctx);
int measure(const char* s, size_t n, FontHasFn fontHas, TextWidthFn textWidth,
            int emojiAdvance, void* ctx);

// Unpack glyph `bits` (side x side, MSB-first bitstream) into `out`, one
// row per ceil(side / 8) bytes, as Display::drawBitmap1 expects.
void unpackRows(const uint8_t* bits, int side, uint8_t* out);

}  // namespace emoji_text
