#pragma once

// UTF-8 decoding and the on-device font character policy.
//
// The anti-aliased bitmap fonts (src/fonts/InterAA*.h) cover a fixed set of
// codepoints (see tools/gen_aa_font.py). Peer-supplied strings (contact
// names, channel messages, node names) must be reduced to that set before
// they reach the renderer. lua/util/charset.lua implements the same policy
// for Lua; tools/tests/test_font_charset.cpp and tools/tests/charset.lua pin
// both to the same behaviour.
//
// Header-only and free of Arduino/LovyanGFX includes so the host tests can
// compile it with a plain g++.

#include <cstddef>
#include <cstdint>

namespace font_charset {

constexpr uint32_t kInvalid = 0xFFFFFFFFu;

// Decode one UTF-8 sequence from s[i..len). Advances `i` past it and returns
// the codepoint. On malformed input (stray continuation byte, truncated or
// overlong sequence, surrogate, > U+10FFFF) returns kInvalid and advances by
// exactly one byte so the caller can resynchronise on the next byte.
inline uint32_t decodeUtf8(const char* s, size_t len, size_t& i) {
    const uint8_t b0 = static_cast<uint8_t>(s[i]);
    if (b0 < 0x80) { i += 1; return b0; }

    size_t need;
    uint32_t cp, minCp;
    if (b0 >= 0xC2 && b0 <= 0xDF)      { need = 1; cp = b0 & 0x1F; minCp = 0x80; }
    else if (b0 >= 0xE0 && b0 <= 0xEF) { need = 2; cp = b0 & 0x0F; minCp = 0x800; }
    else if (b0 >= 0xF0 && b0 <= 0xF4) { need = 3; cp = b0 & 0x07; minCp = 0x10000; }
    else { i += 1; return kInvalid; }   // continuation byte, C0/C1, F5..FF

    if (need >= len - i) { i += 1; return kInvalid; }   // truncated
    for (size_t k = 1; k <= need; ++k) {
        const uint8_t b = static_cast<uint8_t>(s[i + k]);
        if ((b & 0xC0) != 0x80) { i += 1; return kInvalid; }
        cp = (cp << 6) | (b & 0x3F);
    }
    if (cp < minCp || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) {
        i += 1;
        return kInvalid;
    }
    i += need + 1;
    return cp;
}

// Codepoints the AA fonts have glyphs for: printable ASCII, Latin-1
// Supplement (U+00A0..U+00FF without the soft hyphen), en/em dash, curly
// quotes, bullet, ellipsis, euro sign and the four arrows.
inline bool isCovered(uint32_t cp) {
    if (cp >= 0x20 && cp <= 0x7E) return true;
    if (cp >= 0xA0 && cp <= 0xFF) return cp != 0xAD;
    switch (cp) {
        case 0x2013: case 0x2014:
        case 0x2018: case 0x2019: case 0x201C: case 0x201D:
        case 0x2022: case 0x2026: case 0x20AC:
        case 0x2190: case 0x2191: case 0x2192: case 0x2193:
            return true;
        default:
            return false;
    }
}

// Codepoints that carry no visible glyph and are dropped outright instead of
// being replaced by '?': C0/C1 controls, DEL, soft hyphen, zero-width and
// bidi-control characters, BOM.
inline bool isStripped(uint32_t cp) {
    if (cp < 0x20 || (cp >= 0x7F && cp <= 0x9F)) return true;
    if (cp == 0xAD || cp == 0xFEFF || cp == 0x2060) return true;
    if (cp >= 0x200B && cp <= 0x200F) return true;
    if (cp >= 0x202A && cp <= 0x202E) return true;
    if (cp >= 0x2066 && cp <= 0x2069) return true;
    return false;
}

// Copy `in` to `out` keeping covered characters, dropping stripped ones and
// invalid UTF-8, and replacing every other character with a single '?'.
// Writes a NUL terminator; returns the output length. `cap` includes the
// terminator, so at most cap-1 bytes of text are written and a multi-byte
// character is never cut in half.
inline size_t sanitize(const char* in, size_t len, char* out, size_t cap) {
    if (cap == 0) return 0;
    size_t o = 0, i = 0;
    while (i < len) {
        const size_t start = i;
        const uint32_t cp = decodeUtf8(in, len, i);
        if (cp == kInvalid || isStripped(cp)) continue;
        if (isCovered(cp)) {
            const size_t n = i - start;
            if (o + n > cap - 1) break;
            for (size_t k = 0; k < n; ++k) out[o++] = in[start + k];
        } else {
            if (o + 1 > cap - 1) break;
            out[o++] = '?';
        }
    }
    out[o] = '\0';
    return o;
}

}  // namespace font_charset
