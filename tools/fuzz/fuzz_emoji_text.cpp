// Fuzzes the UTF-8 / emoji segmentation behind Display::drawText and
// Display::textWidth (src/util/emoji_text.cpp). Invariants: segments tile
// the input exactly, never run past it, and measure() equals the sum the
// draw loop would advance by.
#include "util/emoji_text.h"
#include "fonts/emoji_glyphs.h"
#include <cassert>
#include <cstring>

// Pretend font: printable ASCII plus U+2190..2195, like Ark Pixel's arrows.
static bool fontHas(uint32_t cp, void*) {
    return (cp >= 0x20 && cp <= 0x7E) || (cp >= 0x2190 && cp <= 0x2195);
}

// One "pixel" per byte, so the result depends on the exact split.
static int textWidth(const char*, size_t len, void*) { return (int)len * 3; }

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    const char* s = reinterpret_cast<const char*>(data);
    size_t pos = 0;
    int width = 0, emoji = 0;
    bool otherText = false;
    while (pos < size) {
        emoji_text::Segment seg = emoji_text::next(s, size, pos, fontHas, nullptr);
        assert(seg.start == pos);
        assert(seg.len > 0 && seg.len <= size - pos);
        if (seg.kind == emoji_text::Kind::Text) {
            width += textWidth(s + pos, seg.len, nullptr);
            for (size_t i = 0; i < seg.len; i++) {
                char c = s[pos + i];
                if (c != ' ' && c != '\t' && c != '\n' && c != '\r') otherText = true;
            }
        } else if (seg.kind == emoji_text::Kind::Emoji) {
            width += 12;
            emoji++;
            if (seg.cp != emoji_text::kFlagCluster) {
                assert(emoji_text::isEmojiBase(seg.cp, fontHas, nullptr));
                int idx = emoji_glyphs::find(seg.cp);
                if (idx >= 0) assert(emoji_glyphs::codepoint(idx) == seg.cp);
            }
        } else {
            assert(seg.cp == 0);
        }
        pos += seg.len;
    }
    assert(pos == size);
    assert(emoji_text::measure(s, size, fontHas, textWidth, 12, nullptr) == width);
    assert(emoji_text::emojiOnlyCount(s, size, fontHas, nullptr) == (otherText ? 0 : emoji));
    if (size >= emoji_glyphs::kBytes16) {
        uint8_t rows[32];
        emoji_text::unpackRows(data, 16, rows);
        assert(memcmp(rows, data, 32) == 0);  // 16 px rows are already byte-aligned
    }
    return 0;
}
