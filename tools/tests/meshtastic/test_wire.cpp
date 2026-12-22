// Host test for src/mesh/meshtastic_wire.{h,cpp}. Known answers come from
// the upstream source (meshtastic/firmware eaaaa1b), Meshtastic's documented
// regional defaults, NIST SP 800-38A, and a ciphertext produced with
// `openssl enc -aes-128-ctr` on the command line. The same vectors are in
// test_mt_wire.py for the Python reference, so the two implementations
// are pinned to each other.

#include "mesh/meshtastic_wire.h"

#include <openssl/evp.h>

#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

static int failures = 0;

#define CHECK(cond)                                                     \
    do {                                                                \
        if (!(cond)) {                                                  \
            std::printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            failures++;                                                 \
        }                                                               \
    } while (0)

static std::vector<uint8_t> hex(const char* s) {
    std::vector<uint8_t> out;
    for (size_t i = 0; s[i] && s[i + 1]; i += 2) {
        unsigned v;
        std::sscanf(s + i, "%2x", &v);
        out.push_back((uint8_t)v);
    }
    return out;
}

static bool ctr(const uint8_t* key, size_t keyLen, const uint8_t iv[16],
                const uint8_t* in, uint8_t* out, size_t len) {
    const EVP_CIPHER* c = keyLen == 16 ? EVP_aes_128_ctr() : keyLen == 32 ? EVP_aes_256_ctr() : nullptr;
    if (!c) return false;
    EVP_CIPHER_CTX* ctx = EVP_CIPHER_CTX_new();
    int n = 0, m = 0;
    std::vector<uint8_t> tmp(len + 16);
    bool ok = EVP_EncryptInit_ex(ctx, c, nullptr, key, iv) == 1 &&
              EVP_EncryptUpdate(ctx, tmp.data(), &n, in, (int)len) == 1 &&
              EVP_EncryptFinal_ex(ctx, tmp.data() + n, &m) == 1;
    EVP_CIPHER_CTX_free(ctx);
    if (ok) memcpy(out, tmp.data(), len);
    return ok;
}

static const std::vector<uint8_t> kDefault = hex("d4f1bb3a20290759f0bcffabcf4e6901");

static void testSlots() {
    CHECK(mt::djb2("") == 5381);
    CHECK(mt::djb2("a") == 5381u * 33 + 97);
    CHECK(mt::djb2("LongFast") == 0x07C63403u);

    const mt::Preset* lf = mt::findPreset("LongFast");
    CHECK(lf && lf->bwKhz == 250.0f && lf->sf == 11 && lf->cr == 5);
    const mt::Preset* mf = mt::findPreset("MediumFast");
    CHECK(mf && mf->bwKhz == 250.0f && mf->sf == 9 && mf->cr == 5);
    const mt::Preset* ls = mt::findPreset("LongSlow");
    CHECK(ls && ls->bwKhz == 125.0f && ls->sf == 12 && ls->cr == 8);
    const mt::Preset* st = mt::findPreset("ShortTurbo");
    CHECK(st && st->bwKhz == 500.0f && st->sf == 7 && st->cr == 5);
    CHECK(mt::findPreset("longfast") == nullptr);
    CHECK(mt::findPreset(nullptr) == nullptr);

    struct { const char* region; uint32_t slot, count; float mhz; } want[] = {
        {"US", 20, 104, 906.875f},
        {"EU_868", 1, 1, 869.525f},
        {"EU_433", 4, 4, 433.875f},
        {"ANZ", 20, 52, 919.875f},
    };
    for (auto& w : want) {
        const mt::Region* r = mt::findRegion(w.region);
        mt::Slot s{};
        CHECK(r && mt::frequencySlot(*r, *lf, nullptr, s));
        CHECK(s.slot == w.slot && s.count == w.count);
        CHECK(std::fabs(s.mhz - w.mhz) < 0.001f);
    }
    // A named primary channel hashes its own name.
    mt::Slot s{};
    CHECK(mt::frequencySlot(*mt::findRegion("US"), *lf, "a", s));
    CHECK(s.slot == (5381u * 33 + 97) % 104 + 1);
    // An empty name is the default channel.
    CHECK(mt::frequencySlot(*mt::findRegion("US"), *lf, "", s) && s.slot == 20);
    // EU_868 holds one 250 kHz slot and two 125 kHz slots.
    CHECK(mt::frequencySlot(*mt::findRegion("EU_868"), *ls, nullptr, s) && s.count == 2);
    // A 500 kHz preset does not fit in the 250 kHz EU_868 band (upstream
    // leaves the turbo presets out of PRESETS_EU_868).
    CHECK(!mt::frequencySlot(*mt::findRegion("EU_868"), *st, nullptr, s));
    CHECK(mt::findRegion("XX") == nullptr);
}

static void testHeader() {
    auto raw = hex("ffffffff78563412efcdab896b080012");
    mt::Header h;
    CHECK(mt::parseHeader(raw.data(), raw.size(), h));
    CHECK(h.to == mt::kBroadcast && h.from == 0x12345678u && h.id == 0x89ABCDEFu);
    CHECK(h.hopLimit == 3 && h.wantAck && !h.viaMqtt && h.hopStart == 3);
    CHECK(h.channel == 0x08 && h.nextHop == 0 && h.relayNode == 0x12);
    uint8_t back[16];
    mt::writeHeader(h, back);
    CHECK(memcmp(back, raw.data(), 16) == 0);
    raw[12] = 0x10;
    CHECK(mt::parseHeader(raw.data(), raw.size(), h) && h.viaMqtt && h.hopLimit == 0 && h.hopStart == 0);
    CHECK(!mt::parseHeader(raw.data(), 15, h));
    CHECK(!mt::parseHeader(nullptr, 16, h));

    // getHopsAway(): hop_start - hop_limit; unknown when hop_start is 0
    // without a bitfield, or when hop_start < hop_limit.
    mt::Header a;
    a.hopStart = 3; a.hopLimit = 3; CHECK(mt::hopsAway(a, false) == 0);
    a.hopStart = 3; a.hopLimit = 1; CHECK(mt::hopsAway(a, false) == 2);
    a.hopStart = 7; a.hopLimit = 0; CHECK(mt::hopsAway(a, true) == 7);
    a.hopStart = 0; a.hopLimit = 0; CHECK(mt::hopsAway(a, false) == -1);
    a.hopStart = 0; a.hopLimit = 0; CHECK(mt::hopsAway(a, true) == 0);
    a.hopStart = 2; a.hopLimit = 3; CHECK(mt::hopsAway(a, true) == -1);
}

static void testKeys() {
    uint8_t key[32];
    bool ok = false;
    uint8_t one = 1, two = 2, ten = 10, zero = 0;
    CHECK(mt::expandPsk(&one, 1, key, &ok) == 16 && ok && memcmp(key, kDefault.data(), 16) == 0);
    CHECK(mt::expandPsk(&two, 1, key) == 16 && memcmp(key, kDefault.data(), 15) == 0 && key[15] == 0x02);
    CHECK(mt::expandPsk(&ten, 1, key) == 16 && key[15] == 0x0a);
    CHECK(mt::expandPsk(&zero, 1, key, &ok) == 0 && ok);
    CHECK(mt::expandPsk(nullptr, 0, key, &ok) == 0 && ok);
    const uint8_t shortKey[3] = {'a', 'b', 'c'};
    CHECK(mt::expandPsk(shortKey, 3, key) == 16 && memcmp(key, "abc", 3) == 0 && key[3] == 0 && key[15] == 0);
    uint8_t k16[16], k20[20], k32[32], k33[33] = {0};
    for (int i = 0; i < 32; i++) { if (i < 16) k16[i] = (uint8_t)i; if (i < 20) k20[i] = (uint8_t)i; k32[i] = (uint8_t)i; }
    CHECK(mt::expandPsk(k16, 16, key) == 16 && memcmp(key, k16, 16) == 0);
    CHECK(mt::expandPsk(k20, 20, key) == 32 && memcmp(key, k20, 20) == 0 && key[20] == 0 && key[31] == 0);
    CHECK(mt::expandPsk(k32, 32, key) == 32 && memcmp(key, k32, 32) == 0);
    CHECK(mt::expandPsk(k33, 33, key, &ok) == 0 && !ok);

    CHECK(mt::channelHash("LongFast", kDefault.data(), 16) == 0x08);
    CHECK(mt::channelHash("LongFast", nullptr, 0) == 0x0A);
    CHECK(mt::channelHash("MediumFast", kDefault.data(), 16) == 0x1F);
    CHECK(mt::isPublicKey(kDefault.data(), 16));
    mt::expandPsk(&ten, 1, key);
    CHECK(mt::isPublicKey(key, 16));
    CHECK(!mt::isPublicKey(k16, 16));
    CHECK(!mt::isPublicKey(k32, 32));

    uint8_t iv[16];
    mt::nonce(0x11223344u, 0xAABBCCDDu, iv);
    CHECK(memcmp(iv, hex("4433221100000000ddccbbaa00000000").data(), 16) == 0);

    // The cipher the test supplies, against NIST SP 800-38A F.5.1 block 1.
    auto nk = hex("2b7e151628aed2a6abf7158809cf4f3c");
    auto niv = hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff");
    auto npt = hex("6bc1bee22e409f96e93d7e117393172a");
    uint8_t out[16];
    CHECK(ctr(nk.data(), 16, niv.data(), npt.data(), out, 16));
    CHECK(memcmp(out, hex("874d6191b620e3261bef6864990db6ce").data(), 16) == 0);
}

static void testProtobuf() {
    auto plain = hex("080112026869");
    mt::Data d;
    CHECK(mt::parseData(plain.data(), plain.size(), d));
    CHECK(d.portnum == mt::kPortText && d.payloadLen == 2 && memcmp(d.payload, "hi", 2) == 0);
    CHECK(!d.hasBitfield && !d.wantResponse && d.requestId == 0);
    uint8_t buf[64];
    CHECK(mt::buildData(d, buf, sizeof(buf)) == plain.size() && memcmp(buf, plain.data(), plain.size()) == 0);
    CHECK(mt::buildData(d, buf, 5) == 0);

    // want_response, request_id (fixed32, tag 0x35), bitfield (tag 0x48),
    // and an unknown field 15 (varint) that must be skipped.
    auto full = hex("0805" "1202" "1800" "1801" "35" "78563412" "4801" "7807");
    CHECK(mt::parseData(full.data(), full.size(), d));
    CHECK(d.portnum == mt::kPortRouting && d.wantResponse && d.requestId == 0x12345678u);
    CHECK(d.hasBitfield && d.bitfield == 1 && d.payloadLen == 2);

    const char* bad[] = {"", "12026869", "08", "0001", "ffffffffffffffffffffffff",
                         "0801120568", "0a0101", "08011a00", "080135785634", "0b"};
    for (const char* b : bad) {
        auto v = hex(b);
        CHECK(!mt::parseData(v.data(), v.size(), d));
    }

    // User { id "!12345678", long_name "Test Node", short_name "TN",
    // hw_model 255 (PRIVATE_HW), public_key 32 bytes }.
    std::string u = "0a09" "213132333435363738" "1209" "54657374204e6f6465" "1a02" "544e" "28ff01" "4220";
    for (int i = 0; i < 32; i++) u += "aa";
    auto uv = hex(u.c_str());
    mt::User user;
    CHECK(mt::parseUser(uv.data(), uv.size(), user));
    CHECK(strcmp(user.id, "!12345678") == 0 && strcmp(user.longName, "Test Node") == 0);
    CHECK(strcmp(user.shortName, "TN") == 0 && user.hwModel == 255 && user.hasPublicKey);
    mt::User mine;
    strcpy(mine.id, "!12345678");
    strcpy(mine.longName, "Test Node");
    strcpy(mine.shortName, "TN");
    mine.hwModel = 255;
    size_t n = mt::buildUser(mine, buf, sizeof(buf));
    CHECK(n == 29 && memcmp(buf, uv.data(), n) == 0);
    mt::User back;
    CHECK(mt::parseUser(buf, n, back) && !back.hasPublicKey && strcmp(back.longName, "Test Node") == 0);
    // Over-long strings are truncated, never overflow.
    std::string longName = "1228";
    for (int i = 0; i < 40; i++) longName += "41";
    auto lv = hex(longName.c_str());
    CHECK(mt::parseUser(lv.data(), lv.size(), user) && strlen(user.longName) == 40);
    std::string tooLong = "1a09" "414243444546474849";
    auto tv = hex(tooLong.c_str());
    CHECK(mt::parseUser(tv.data(), tv.size(), user) && strcmp(user.shortName, "ABCDE") == 0);
    auto trunc = hex("0a09213132");
    CHECK(!mt::parseUser(trunc.data(), trunc.size(), user));

    // Position { latitude_i 521234567, longitude_i -45678901 (sfixed32),
    // altitude 12, time 0x65000000 }.
    auto pv = hex("0d" "8768111f" "15" "cbfe46fd" "180c" "25" "00000065");
    mt::Position pos;
    CHECK(mt::parsePosition(pv.data(), pv.size(), pos));
    CHECK(pos.hasLat && pos.latI == 521234567 && pos.hasLon && pos.lonI == -45678901);
    CHECK(pos.hasAlt && pos.altM == 12 && pos.time == 0x65000000u);
    auto pempty = hex("");
    CHECK(mt::parsePosition(pempty.data(), 0, pos) && !pos.hasLat && !pos.hasLon);
    auto pbad = hex("0d8768");
    CHECK(!mt::parsePosition(pbad.data(), pbad.size(), pos));

    CHECK(mt::buildRoutingAck(buf, sizeof(buf)) == 2 && buf[0] == 0x18 && buf[1] == 0x00);
}

static void testFrames() {
    // Stock LongFast channel. Ciphertext from the command line:
    //   printf '\x08\x01\x12\x02hi' | openssl enc -aes-128-ctr
    //     -K d4f1bb3a20290759f0bcffabcf4e6901 -iv efcdab89000000007856341200000000
    auto frame = hex("ffffffff78563412efcdab896b080012" "d416e529c602");
    mt::Header h;
    CHECK(mt::parseHeader(frame.data(), frame.size(), h));
    mt::Channel chans[3] = {
        {"Other", kDefault.data(), 16},
        {"LongFast", kDefault.data(), 16},
        {"LongFast", nullptr, 0},
    };
    uint8_t plain[mt::kMaxBody];
    mt::Data d;
    CHECK(mt::openFrame(frame.data(), frame.size(), h, chans, 3, ctr, plain, d) == 1);
    CHECK(d.portnum == mt::kPortText && d.payloadLen == 2 && memcmp(d.payload, "hi", 2) == 0);

    // Same hash, different key (two bytes swapped): no message comes out.
    auto swapped = kDefault;
    std::swap(swapped[0], swapped[1]);
    mt::Channel wrong[1] = {{"LongFast", swapped.data(), 16}};
    CHECK(mt::channelHash("LongFast", swapped.data(), 16) == 0x08);
    CHECK(mt::openFrame(frame.data(), frame.size(), h, wrong, 1, ctr, plain, d) == -1);
    // Hash mismatch, header only, oversize.
    CHECK(mt::openFrame(frame.data(), frame.size(), h, chans, 1, ctr, plain, d) == -1);
    CHECK(mt::openFrame(frame.data(), 16, h, chans, 3, ctr, plain, d) == -1);
    CHECK(mt::openFrame(frame.data(), 256, h, chans, 3, ctr, plain, d) == -1);

    // Sealing the same message reproduces the frame byte for byte.
    mt::Data out;
    out.portnum = mt::kPortText;
    out.payload = reinterpret_cast<const uint8_t*>("hi");
    out.payloadLen = 2;
    mt::Header oh = h;
    oh.channel = 0;
    uint8_t sealed[mt::kMaxFrame];
    size_t n = mt::sealFrame(oh, chans[1], out, ctr, sealed, sizeof(sealed));
    CHECK(n == frame.size() && memcmp(sealed, frame.data(), n) == 0);

    // AES-256 private channel and an unencrypted channel round trip.
    uint8_t k32[32];
    for (int i = 0; i < 32; i++) k32[i] = (uint8_t)(0xA0 + i);
    mt::Channel priv{"ezos-test", k32, 32};
    n = mt::sealFrame(oh, priv, out, ctr, sealed, sizeof(sealed));
    CHECK(n == 22 && memcmp(sealed + 16, "\x08\x01\x12\x02hi", 6) != 0);
    mt::Header ph;
    CHECK(mt::parseHeader(sealed, n, ph) && ph.channel == mt::channelHash("ezos-test", k32, 32));
    CHECK(mt::openFrame(sealed, n, ph, &priv, 1, ctr, plain, d) == 0 && d.payloadLen == 2);
    n = mt::sealFrame(oh, chans[2], out, ctr, sealed, sizeof(sealed));
    CHECK(n == 22 && memcmp(sealed + 16, "\x08\x01\x12\x02hi", 6) == 0);

    // The longest text that fits: 255 - 16 header - 5 Data overhead = 234.
    std::string big(234, 'x');
    out.payload = reinterpret_cast<const uint8_t*>(big.data());
    out.payloadLen = big.size();
    CHECK(mt::sealFrame(oh, chans[1], out, ctr, sealed, sizeof(sealed)) == 255);
    big += 'x';
    out.payload = reinterpret_cast<const uint8_t*>(big.data());
    out.payloadLen = big.size();
    CHECK(mt::sealFrame(oh, chans[1], out, ctr, sealed, sizeof(sealed)) == 0);
}

static void testDedup() {
    mt::Dedup dd;
    CHECK(!dd.seen(1, 100));
    CHECK(dd.seen(1, 100));       // the same packet through a second repeater
    CHECK(!dd.seen(2, 100));      // another sender may reuse an id
    CHECK(!dd.seen(1, 101));
    // 64 newer packets push the first one out of the window.
    for (uint32_t i = 0; i < 64; i++) CHECK(!dd.seen(9, 1000 + i));
    CHECK(!dd.seen(1, 100));
    CHECK(dd.seen(9, 1063));
    dd.clear();
    CHECK(!dd.seen(9, 1063));
}

int main() {
    testSlots();
    testHeader();
    testKeys();
    testProtobuf();
    testFrames();
    testDedup();
    if (failures) return 1;
    std::printf("meshtastic_wire tests passed\n");
    return 0;
}
