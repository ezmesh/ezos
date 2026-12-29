#include "emoji_text.h"

#include "../fonts/emoji_glyphs.h"

namespace emoji_text {

bool isEmojiBase(uint32_t cp, FontHasFn fontHas, void* ctx) {
    if (isModifier(cp)) return false;
    if (fontHas && fontHas(cp, ctx)) return false;
    return isRegionalIndicator(cp) || emoji_glyphs::find(cp) >= 0 || isEmojiRange(cp);
}

// Byte length of the modifiers / ZWJ joins following an emoji base at
// s[pos..n). A ZWJ swallows the next scalar too (whatever it is), then its
// own modifiers, so "man ZWJ woman ZWJ girl" is one cluster.
static size_t absorbModifiers(const char* s, size_t n, size_t pos) {
    size_t p = pos;
    while (p < n) {
        uint32_t cp;
        size_t l = decode(s + p, n - p, &cp);
        if (cp == 0x200D) {
            p += l;
            if (p < n) {
                uint32_t joined;
                size_t jl = decode(s + p, n - p, &joined);
                // A ZWJ followed by text (or a NUL) joins nothing; stop so the
                // text is still drawn.
                if (joined < 0x80 && joined != 0) break;
                p += jl;
            }
            continue;
        }
        if (!isModifier(cp)) break;
        p += l;
    }
    return p - pos;
}

Segment next(const char* s, size_t n, size_t pos, FontHasFn fontHas, void* ctx) {
    Segment seg{Kind::Text, pos, 0, 0};
    uint32_t cp;
    size_t l = decode(s + pos, n - pos, &cp);
    if (isModifier(cp)) {
        seg.kind = Kind::Skip;
        seg.len = l;
        return seg;
    }
    if (isEmojiBase(cp, fontHas, ctx)) {
        seg.kind = Kind::Emoji;
        seg.cp = cp;
        size_t p = pos + l;
        if (isRegionalIndicator(cp) && p < n) {
            uint32_t cp2;
            size_t l2 = decode(s + p, n - p, &cp2);
            if (isRegionalIndicator(cp2)) {
                seg.cp = kFlagCluster;
                p += l2;
            }
        }
        p += absorbModifiers(s, n, p);
        seg.len = p - pos;
        return seg;
    }
    size_t p = pos + l;
    while (p < n) {
        size_t l2 = decode(s + p, n - p, &cp);
        if (isModifier(cp) || isEmojiBase(cp, fontHas, ctx)) break;
        p += l2;
    }
    seg.len = p - pos;
    return seg;
}

int emojiOnlyCount(const char* s, size_t n, FontHasFn fontHas, void* ctx) {
    int count = 0;
    size_t pos = 0;
    while (pos < n) {
        Segment seg = next(s, n, pos, fontHas, ctx);
        if (seg.kind == Kind::Emoji) {
            count++;
        } else if (seg.kind == Kind::Text) {
            for (size_t i = 0; i < seg.len; i++) {
                char c = s[seg.start + i];
                if (c != ' ' && c != '\t' && c != '\n' && c != '\r') return 0;
            }
        }
        pos += seg.len;
    }
    return count;
}

int measure(const char* s, size_t n, FontHasFn fontHas, TextWidthFn textWidth,
            int emojiAdvance, void* ctx) {
    int w = 0;
    size_t pos = 0;
    while (pos < n) {
        Segment seg = next(s, n, pos, fontHas, ctx);
        if (seg.kind == Kind::Text) w += textWidth(s + seg.start, seg.len, ctx);
        else if (seg.kind == Kind::Emoji) w += emojiAdvance;
        pos += seg.len;
    }
    return w;
}

void unpackRows(const uint8_t* bits, int side, uint8_t* out) {
    int stride = (side + 7) / 8;
    for (int i = 0; i < stride * side; i++) out[i] = 0;
    for (int y = 0; y < side; y++) {
        for (int x = 0; x < side; x++) {
            int bit = y * side + x;
            if (bits[bit >> 3] & (0x80 >> (bit & 7))) {
                out[y * stride + (x >> 3)] |= (uint8_t)(0x80 >> (x & 7));
            }
        }
    }
}

}  // namespace emoji_text
