// Host test for src/util/ota_ptable.h: which downloaded partition tables
// a full-image OTA may write from the running app (issue #442).
#include "util/ota_ptable.h"

#include <cstdio>
#include <vector>

static int failures = 0;

struct Row { uint8_t type, subtype; uint32_t offset, size; };

// Encodes rows the way gen_esp32part.py does: 32-byte entries, an MD5
// row (contents not checked here), then 0xFF to the end of 3 KiB.
static std::vector<uint8_t> table(const std::vector<Row>& rows, bool endMarker = true) {
    std::vector<uint8_t> b(0xC00, 0xFF);
    size_t o = 0;
    auto w32 = [&](size_t at, uint32_t v) {
        for (int i = 0; i < 4; i++) b[at + i] = (uint8_t)(v >> (8 * i));
    };
    for (const Row& r : rows) {
        b[o] = 0xAA; b[o + 1] = 0x50; b[o + 2] = r.type; b[o + 3] = r.subtype;
        w32(o + 4, r.offset); w32(o + 8, r.size);
        for (int i = 12; i < 32; i++) b[o + i] = 0;
        o += 32;
    }
    b[o] = 0xEB; b[o + 1] = 0xEB;
    for (int i = 2; i < 32; i++) b[o + i] = (uint8_t)i;
    if (!endMarker) for (size_t i = o + 32; i < b.size(); i++) b[i] = 0xAA;
    return b;
}

// partitions_16MB.csv
static const std::vector<Row> kCur = {
    {1, 0x02, 0x9000, 0x5000},     // nvs
    {1, 0x00, 0xe000, 0x2000},     // otadata
    {0, 0x10, 0x10000, 0x400000},  // app0
    {0, 0x11, 0x410000, 0x400000}, // app1
    {1, 0x82, 0x810000, 0x7E0000}, // spiffs
    {1, 0x03, 0xFF0000, 0x10000},  // coredump
};

static void expect(const char* name, const std::vector<Row>& next, uint32_t target,
                   size_t appLen, bool allowed, bool endMarker = true) {
    auto c = table(kCur), n = table(next, endMarker);
    const char* r = ota_ptable::writeRefusal(c.data(), c.size(), n.data(), n.size(), target,
                                             appLen);
    if ((r == nullptr) != allowed) {
        printf("FAIL %s: %s\n", name, r ? r : "allowed");
        failures++;
    } else {
        printf("ok   %s%s%s\n", name, r ? " -- " : "", r ? r : "");
    }
}

int main() {
    const uint32_t app1 = 0x410000;
    const size_t len = 0x200000;
    auto t = kCur;

    expect("identical table", t, app1, len, true);

    t = kCur; t[4].size = 0x700000; t[5] = {1, 0x03, 0xF10000, 0x10000};
    expect("spiffs shrunk, coredump moved", t, app1, len, true);

    t = kCur; t[0].size = 0x4000;
    expect("nvs resized (data loss, still boots)", t, app1, len, true);

    t = kCur; t[3].offset = 0x420000;
    expect("app1 moved", t, app1, len, false);

    t = kCur; t[2].size = 0x300000;
    expect("app0 resized", t, app1, len, false);

    t = kCur; t[1].offset = 0xd000;
    expect("otadata moved", t, app1, len, false);

    t = kCur; t.erase(t.begin() + 1);
    expect("otadata dropped", t, app1, len, false);

    t = kCur; t.push_back({0, 0x12, 0xA00000, 0x100000}); t[4].size = 0x1F0000;
    expect("ota_2 added", t, app1, len, false);

    t = kCur; t[4].offset = 0x700000; t[4].size = 0x8F0000;
    expect("spiffs over app1", t, app1, len, false);

    t = kCur; t[0].offset = 0x8000;
    expect("nvs over partition table", t, app1, len, false);

    expect("app larger than slot", kCur, app1, 0x400001, false);
    expect("target not an app slot", kCur, 0x810000, len, false);
    expect("no end marker", kCur, app1, len, false, false);

    {
        auto c = table(kCur);
        std::vector<uint8_t> junk(0xC00, 0x00);
        const char* r = ota_ptable::writeRefusal(c.data(), c.size(), junk.data(), junk.size(),
                                                 app1, len);
        if (!r) { printf("FAIL zeroed table allowed\n"); failures++; }
        else printf("ok   zeroed table -- %s\n", r);
    }

    if (failures) { printf("%d failure(s)\n", failures); return 1; }
    printf("all passed\n");
    return 0;
}
