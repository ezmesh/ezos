// Host test for src/util/emoji_text.cpp: UTF-8 decoding, emoji cluster
// fallback (ZWJ, skin tone, variation selector, keycap, flags), unknown
// emoji, font-glyph precedence and width measurement. Run by
// tools/tests/run_all.sh.
#include "../../src/util/emoji_text.cpp"
#include "../../src/fonts/emoji_glyphs.cpp"

#include <cassert>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

using emoji_text::Kind;

// Stand-in for Ark Pixel: printable ASCII plus the U+2190..2195 arrows.
static bool fontHas(uint32_t cp, void*) {
    return (cp >= 0x20 && cp <= 0x7E) || (cp >= 0x2190 && cp <= 0x2195);
}
static int width5(const char*, size_t len, void*) { return (int)len * 5; }

struct Seg { Kind kind; std::string bytes; uint32_t cp; };

static std::vector<Seg> segments(const std::string& s) {
    std::vector<Seg> out;
    size_t pos = 0;
    while (pos < s.size()) {
        emoji_text::Segment g = emoji_text::next(s.data(), s.size(), pos, fontHas, nullptr);
        assert(g.start == pos && g.len > 0);
        out.push_back({g.kind, s.substr(g.start, g.len), g.cp});
        pos += g.len;
    }
    return out;
}

static void testDecode() {
    uint32_t cp;
    assert(emoji_text::decode("A", 1, &cp) == 1 && cp == 'A');
    assert(emoji_text::decode("\xC3\xA9", 2, &cp) == 2 && cp == 0xE9);
    assert(emoji_text::decode("\xE2\x86\x92", 3, &cp) == 3 && cp == 0x2192);
    assert(emoji_text::decode("\xF0\x9F\x98\x80", 4, &cp) == 4 && cp == 0x1F600);
    // Truncated, overlong, surrogate, out of range, stray continuation.
    assert(emoji_text::decode("\xF0\x9F\x98", 3, &cp) == 1 && cp == 0xFFFD);
    assert(emoji_text::decode("\xC0\xAF", 2, &cp) == 1 && cp == 0xFFFD);
    assert(emoji_text::decode("\xE0\x80\xAF", 3, &cp) == 1 && cp == 0xFFFD);
    assert(emoji_text::decode("\xED\xA0\x80", 3, &cp) == 1 && cp == 0xFFFD);
    assert(emoji_text::decode("\xF4\x90\x80\x80", 4, &cp) == 1 && cp == 0xFFFD);
    assert(emoji_text::decode("\x80", 1, &cp) == 1 && cp == 0xFFFD);
}

static void testClusters() {
    // Plain ASCII is one text run.
    auto s = segments("hello world");
    assert(s.size() == 1 && s[0].kind == Kind::Text);

    // Inline emoji splits the run; VS16 is absorbed into the heart.
    s = segments("ok \xF0\x9F\x91\x8D thx \xE2\x9D\xA4\xEF\xB8\x8F!");
    assert(s.size() == 5);
    assert(s[0].kind == Kind::Text && s[0].bytes == "ok ");
    assert(s[1].kind == Kind::Emoji && s[1].cp == 0x1F44D);
    assert(s[2].bytes == " thx ");
    assert(s[3].kind == Kind::Emoji && s[3].cp == 0x2764 && s[3].bytes.size() == 6);
    assert(s[4].bytes == "!");

    // Skin tone falls back to the base emoji.
    s = segments("\xF0\x9F\x91\x8B\xF0\x9F\x8F\xBD");
    assert(s.size() == 1 && s[0].kind == Kind::Emoji && s[0].cp == 0x1F44B);

    // ZWJ family: one cluster, drawn as the first member.
    s = segments("\xF0\x9F\x91\xA8\xE2\x80\x8D\xF0\x9F\x91\xA9\xE2\x80\x8D\xF0\x9F\x91\xA7x");
    assert(s.size() == 2 && s[0].kind == Kind::Emoji && s[0].cp == 0x1F468);
    assert(s[1].bytes == "x");

    // A ZWJ followed by ASCII joins nothing; the text survives.
    s = segments("\xF0\x9F\x98\x80\xE2\x80\x8D" "a");
    assert(s.size() == 2 && s[0].kind == Kind::Emoji && s[1].bytes == "a");

    // Flags: a regional-indicator pair is one flag cluster; a lone one is
    // an emoji without a glyph (placeholder).
    s = segments("\xF0\x9F\x87\xB3\xF0\x9F\x87\xB1 \xF0\x9F\x87\xBA");
    assert(s.size() == 3 && s[0].cp == emoji_text::kFlagCluster);
    assert(s[2].kind == Kind::Emoji && s[2].cp == 0x1F1FA);
    assert(emoji_glyphs::find(0x1F1FA) < 0);

    // Keycap: the digit stays text, FE0F + 20E3 are skipped.
    s = segments("1\xEF\xB8\x8F\xE2\x83\xA3");
    assert(s.size() == 3 && s[0].bytes == "1");
    assert(s[1].kind == Kind::Skip && s[2].kind == Kind::Skip);

    // Unknown emoji (in an emoji block, no glyph) is still an emoji segment.
    s = segments("\xF0\x9F\x80\x80");  // U+1F000 mahjong tile, not in the table
    assert(s.size() == 1 && s[0].kind == Kind::Emoji && emoji_glyphs::find(0x1F000) < 0);

    // Font glyphs win: Ark's arrow is text, not an emoji.
    s = segments("a \xE2\x86\x92 b");
    assert(s.size() == 1 && s[0].kind == Kind::Text);
    // Non-emoji non-ASCII (accent, CJK) stays text for the font.
    s = segments("caf\xC3\xA9 \xE4\xB8\xAD");
    assert(s.size() == 1 && s[0].kind == Kind::Text);
    // Invalid bytes stay text too (the font draws what it always drew).
    s = segments("\xFF\xF0\x9F");
    assert(s.size() == 1 && s[0].kind == Kind::Text);
}

static void testTable() {
    assert(emoji_glyphs::kCount > 1000);
    for (int i = 1; i < (int)emoji_glyphs::kCount; i++)
        assert(emoji_glyphs::kKeys[i - 1] < emoji_glyphs::kKeys[i]);
    for (uint32_t cp : {0x1F600u, 0x1F44Du, 0x2764u, 0x2B50u, 0x1F525u}) {
        int i = emoji_glyphs::find(cp);
        assert(i >= 0 && emoji_glyphs::codepoint(i) == cp);
    }
    assert(emoji_glyphs::find('A') < 0);
    assert(emoji_glyphs::find(0xF600) < 0);   // folded key of U+1F600 must not alias
    assert(emoji_glyphs::find(0x2F600) < 0);
    size_t total = 0;
    for (int g = 0; g < emoji_glyphs::kPickerGroupCount; g++) {
        const auto& grp = emoji_glyphs::kPickerGroups[g];
        assert(grp.start == total);
        total += grp.count;
    }
    assert(total > 1000 && total <= emoji_glyphs::kCount);
}

static void testMeasure() {
    // 3 text bytes * 5 + 1 emoji * 12 + 1 byte * 5; the skin tone adds nothing.
    const char* s = "hi \xF0\x9F\x91\x8B\xF0\x9F\x8F\xBD!";
    assert(emoji_text::measure(s, strlen(s), fontHas, width5, 12, nullptr) == 3 * 5 + 12 + 5);
    assert(emoji_text::measure("", 0, fontHas, width5, 12, nullptr) == 0);
    // Keycap: only the digit has width.
    const char* k = "1\xEF\xB8\x8F\xE2\x83\xA3";
    assert(emoji_text::measure(k, strlen(k), fontHas, width5, 12, nullptr) == 5);
}

static void testEmojiOnly() {
    auto count = [](const char* s) {
        return emoji_text::emojiOnlyCount(s, strlen(s), fontHas, nullptr);
    };
    assert(count("\xF0\x9F\x98\x82") == 1);
    assert(count(" \xF0\x9F\x98\x82 \xF0\x9F\x94\xA5 ") == 2);
    assert(count("\xF0\x9F\x91\xA8\xE2\x80\x8D\xF0\x9F\x91\xA9") == 1);
    assert(count("ok \xF0\x9F\x98\x82") == 0);
    assert(count("") == 0);
    assert(count("   ") == 0);
}

static void testUnpack() {
    // A 12 px glyph: bit 0 is row 0 col 0, bit 12 is row 1 col 0.
    uint8_t bits[emoji_glyphs::kBytes12] = {0};
    bits[0] = 0x80;          // (0,0)
    bits[1] = 0x08;          // bit 12 -> (1,0)
    bits[17] = 0x01;         // bit 143 -> (11,11)
    uint8_t rows[24];
    emoji_text::unpackRows(bits, 12, rows);
    assert(rows[0] == 0x80 && rows[1] == 0x00);
    assert(rows[2] == 0x80 && rows[3] == 0x00);
    assert(rows[22] == 0x00 && rows[23] == 0x10);
}

int main() {
    testDecode();
    testClusters();
    testTable();
    testMeasure();
    testEmojiOnly();
    testUnpack();
    puts("emoji_text tests passed");
}
