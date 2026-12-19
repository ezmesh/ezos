// Host tests for the UTF-8 decoder, the font character policy and the AA
// font glyph lookup / measurement.
//
// Build and run from the repository root:
//   g++ -std=c++17 -Wall -Wextra -o /tmp/test_font_charset tools/tests/test_font_charset.cpp
//   /tmp/test_font_charset
//
// Includes the generated font header directly, so the tables the firmware
// ships are what gets checked against font_charset::isCovered().

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

#include "../../src/hardware/aa_font_core.h"
#include "../../src/fonts/InterAA13.h"
#include "../../src/fonts/InterAA13Bold.h"

static int failures = 0;
#define CHECK(cond)                                                        \
    do {                                                                   \
        if (!(cond)) {                                                     \
            std::printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);    \
            ++failures;                                                    \
        }                                                                  \
    } while (0)

using font_charset::kInvalid;

static uint32_t dec(const std::string& s, size_t* next = nullptr) {
    size_t i = 0;
    uint32_t cp = font_charset::decodeUtf8(s.data(), s.size(), i);
    if (next) *next = i;
    return cp;
}

static std::string clean(const std::string& in, size_t cap = 256) {
    char out[512];
    font_charset::sanitize(in.data(), in.size(), out, cap);
    return out;
}

static void testDecoder() {
    size_t n;
    CHECK(dec("A", &n) == 0x41 && n == 1);
    CHECK(dec("\xC3\xA9", &n) == 0xE9 && n == 2);
    CHECK(dec("\xE2\x80\x94", &n) == 0x2014 && n == 3);
    CHECK(dec("\xE2\x82\xAC") == 0x20AC);
    CHECK(dec("\xF0\x9F\x98\x80", &n) == 0x1F600 && n == 4);

    // Malformed input: invalid, and exactly one byte consumed.
    const char* bad[] = {
        "\x80",              // stray continuation
        "\xC0\xAF",          // overlong '/'
        "\xC1\xBF",          // overlong
        "\xE0\x80\xAF",      // overlong 3-byte
        "\xED\xA0\x80",      // surrogate
        "\xF4\x90\x80\x80",  // > U+10FFFF
        "\xF5\x80\x80\x80",  // invalid lead
        "\xC3",              // truncated
        "\xE2\x80",          // truncated
        "\xC3\x28",          // bad continuation
        "\xFF",
    };
    for (const char* b : bad) {
        CHECK(dec(b, &n) == kInvalid);
        CHECK(n == 1);
    }
}

static void testCoverage() {
    const uint32_t yes[] = {0x20, 0x7E, 0xA0, 0xB7, 0xE9, 0xFF, 0x2013, 0x2014,
                            0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2026,
                            0x20AC, 0x2190, 0x2191, 0x2192, 0x2193};
    const uint32_t no[] = {0x1F, 0x7F, 0x80, 0x9F, 0xAD, 0x100, 0x2015, 0x2194,
                           0x4E2D, 0x1F600};
    for (uint32_t cp : yes) CHECK(font_charset::isCovered(cp));
    for (uint32_t cp : no) CHECK(!font_charset::isCovered(cp));
}

static void testSanitize() {
    CHECK(clean("plain") == "plain");
    CHECK(clean("Jos\xC3\xA9") == "Jos\xC3\xA9");
    CHECK(clean("a \xE2\x80\x94 b") == "a \xE2\x80\x94 b");
    CHECK(clean("\x01\x02\x03" "BAD") == "BAD");
    CHECK(clean(std::string("a\0b", 3)) == "ab");
    CHECK(clean("a\x7F" "b\xC2\x85" "c") == "abc");
    CHECK(clean("a\xFF" "b\x80" "c") == "abc");
    CHECK(clean("a\xE2\x80") == "a");
    CHECK(clean("\xE4\xB8\xAD\xE6\x96\x87") == "??");
    CHECK(clean("hi \xF0\x9F\x98\x80!") == "hi ?!");
    CHECK(clean("a\xC2\xAD" "b") == "ab");
    CHECK(clean("a\xE2\x80\x8B" "b") == "ab");
    CHECK(clean("") == "");

    // Capacity: never overruns, never splits a multi-byte character.
    char out[5];
    size_t n = font_charset::sanitize("ab\xC3\xA9\xC3\xA9", 6, out, sizeof(out));
    CHECK(n == 4 && std::strcmp(out, "ab\xC3\xA9") == 0);
    CHECK(font_charset::sanitize("abc", 3, out, 0) == 0);
}

// The generated tables must agree with the policy: every covered codepoint
// has a glyph and nothing else does (soft hyphen included).
#define FONT_VIEW(NS)                                                      \
    aa_font::Font {                                                        \
        NS::alpha_data, reinterpret_cast<const aa_font::Glyph*>(NS::glyphs), \
        NS::ext_cp, NS::ext_count, NS::first_char, NS::last_char,          \
        NS::ascent, NS::y_advance                                          \
    }

static void testGeneratedTables() {
    const aa_font::Font f = FONT_VIEW(InterAA13);
    for (uint32_t cp = 0; cp < 0x3000; ++cp) {
        const bool has = aa_font::findGlyph(f, cp) != nullptr;
        // The generator skips U+00AD and leaves out nothing else.
        CHECK(has == font_charset::isCovered(cp));
        if (has != font_charset::isCovered(cp)) {
            std::printf("  mismatch at U+%04X\n", cp);
            break;
        }
    }
    CHECK(aa_font::findGlyph(f, 0x1F600) == nullptr);
    CHECK(aa_font::findGlyph(f, 0x10020) == nullptr);   // must not alias 0x20

    // ext_cp must be strictly ascending for the binary search.
    for (unsigned i = 1; i < InterAA13::ext_count; ++i) {
        CHECK(InterAA13::ext_cp[i - 1] < InterAA13::ext_cp[i]);
    }
    // Spot check that lookup lands on the right glyph.
    const aa_font::Glyph* e = aa_font::findGlyph(f, 0xE9);
    const aa_font::Glyph* ee = aa_font::findGlyph(f, 'e');
    CHECK(e && ee && e->h > ee->h);   // accent makes e-acute taller
}

static void testMeasure() {
    const aa_font::Font f = FONT_VIEW(InterAA13);
    const aa_font::Font b = FONT_VIEW(InterAA13Bold);

    CHECK(aa_font::textWidth(nullptr, f) == 0);
    CHECK(aa_font::textWidth("", f) == 0);

    // A multi-byte character measures as exactly one glyph.
    CHECK(aa_font::textWidth("\xC3\xA9", f) ==
          ((aa_font::findGlyph(f, 0xE9)->adv + 128) >> 8));
    // Q8.8 sum: width is the rounded sum of advances, not a sum of rounded.
    int sum = 0;
    for (const char* p = "Jos\xC3\xA9"; *p;) {
        size_t i = 0;
        uint32_t cp = font_charset::decodeUtf8(p, std::strlen(p), i);
        sum += aa_font::findGlyph(f, cp)->adv;
        p += i;
    }
    CHECK(aa_font::textWidth("Jos\xC3\xA9", f) == ((sum + 128) >> 8));

    // Drawing and measuring walk the same glyph sequence: a, em dash, b, c
    // are visited; the stray 0x80 byte and the CJK character are skipped.
    int count = 0;
    aa_font::forEachGlyph("a\xE2\x80\x94" "b\x80" "c\xE4\xB8\xAD", f,
        [&](const aa_font::Glyph&, int) { ++count; });
    CHECK(count == 4);

    // Uncovered codepoints and invalid bytes take no space.
    CHECK(aa_font::textWidth("a\xE4\xB8\xAD" "b", f) == aa_font::textWidth("ab", f));
    CHECK(aa_font::textWidth("a\xFF" "b", f) == aa_font::textWidth("ab", f));

    // Bold is wider than regular for the same text.
    CHECK(aa_font::textWidth("Jos\xC3\xA9", b) > aa_font::textWidth("Jos\xC3\xA9", f));
}

int main() {
    testDecoder();
    testCoverage();
    testSanitize();
    testGeneratedTables();
    testMeasure();
    if (failures) {
        std::printf("%d check(s) failed\n", failures);
        return 1;
    }
    std::printf("font_charset tests passed\n");
    return 0;
}
