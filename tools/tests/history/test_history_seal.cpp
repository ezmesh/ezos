// Host tests for the sealed history format (src/util/history_seal.*)
// and HKDF-SHA256 (src/util/hkdf.h): RFC 5869 vector, round trip,
// tamper detection, wrong key, wrong store name, bad header.
#include "util/history_seal.h"
#include "util/hkdf.h"
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

static int failures = 0;
#define CHECK(c) do { if (!(c)) { std::printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)

static std::vector<uint8_t> unhex(const char* h) {
    std::vector<uint8_t> v;
    for (size_t i = 0; h[i] && h[i + 1]; i += 2) {
        unsigned b; std::sscanf(h + i, "%2x", &b); v.push_back((uint8_t)b);
    }
    return v;
}

static void testHkdfRfc5869() {
    // RFC 5869 appendix A.1 and A.3 (empty salt and info).
    auto ikm = unhex("0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b");
    auto salt = unhex("000102030405060708090a0b0c");
    auto info = unhex("f0f1f2f3f4f5f6f7f8f9");
    auto okm = unhex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf"
                     "34007208d5b887185865");
    uint8_t out[42];
    CHECK(ezcrypto::hkdfSha256(salt.data(), salt.size(), ikm.data(), ikm.size(),
                               info.data(), info.size(), out, sizeof(out)));
    CHECK(memcmp(out, okm.data(), 42) == 0);
    auto okm3 = unhex("8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d"
                      "9d201395faa4b61a96c8");
    CHECK(ezcrypto::hkdfSha256(nullptr, 0, ikm.data(), ikm.size(), nullptr, 0, out, 42));
    CHECK(memcmp(out, okm3.data(), 42) == 0);
}

struct Sealed { std::vector<uint8_t> blob; };

static std::vector<uint8_t> sealStr(const uint8_t* key, const char* name, const std::string& pt) {
    uint8_t nonce[ezhist::kNonceLen];
    for (size_t i = 0; i < sizeof(nonce); i++) nonce[i] = (uint8_t)(0xA0 + i);
    std::vector<uint8_t> out(pt.size() + ezhist::kOverhead);
    bool ok = ezhist::seal(key, name, strlen(name), nonce,
                           reinterpret_cast<const uint8_t*>(pt.data()), pt.size(), out.data());
    CHECK(ok);
    return out;
}

static ezhist::OpenResult openStr(const uint8_t* key, const char* name,
                                  const std::vector<uint8_t>& blob, std::string* pt) {
    std::vector<uint8_t> out(blob.size() + 1);
    size_t n = 0;
    auto r = ezhist::open(key, name, strlen(name), blob.data(), blob.size(), out.data(), &n);
    if (r == ezhist::OpenResult::Ok && pt) pt->assign(reinterpret_cast<char*>(out.data()), n);
    return r;
}

static void testFormat() {
    uint8_t priv[64];
    for (int i = 0; i < 64; i++) priv[i] = (uint8_t)i;
    uint8_t key[32], key2[32];
    const char* info = ezhist::kHistoryKeyInfo;
    CHECK(ezcrypto::hkdfSha256(nullptr, 0, priv, 64, (const uint8_t*)info, strlen(info), key, 32));
    priv[0] ^= 1;
    CHECK(ezcrypto::hkdfSha256(nullptr, 0, priv, 64, (const uint8_t*)info, strlen(info), key2, 32));
    CHECK(memcmp(key, key2, 32) != 0);

    const std::string pt = "{\"conversations\":{\"ab\":[{\"text\":\"hi\"}]}}";
    auto blob = sealStr(key, "dm", pt);
    CHECK(blob.size() == pt.size() + 33);
    CHECK(memcmp(blob.data(), "EZH1", 4) == 0 && blob[4] == 1);
    // Ciphertext must not contain the plaintext.
    CHECK(std::string(blob.begin(), blob.end()).find("conversations") == std::string::npos);

    std::string got;
    CHECK(openStr(key, "dm", blob, &got) == ezhist::OpenResult::Ok);
    CHECK(got == pt);

    // Empty plaintext round-trips.
    auto empty = sealStr(key, "ch/#x", "");
    CHECK(openStr(key, "ch/#x", empty, &got) == ezhist::OpenResult::Ok && got.empty());

    // Tamper with every byte position in turn: header bytes give a
    // header error, nonce / ciphertext / tag bytes fail authentication.
    for (size_t i = 0; i < blob.size(); i++) {
        auto t = blob;
        t[i] ^= 0x40;
        auto r = openStr(key, "dm", t, nullptr);
        if (i < 4) CHECK(r == ezhist::OpenResult::BadMagic);
        else if (i == 4) CHECK(r == ezhist::OpenResult::BadVersion);
        else CHECK(r == ezhist::OpenResult::AuthFailed);
    }
    // Truncation.
    auto shortBlob = std::vector<uint8_t>(blob.begin(), blob.begin() + 20);
    CHECK(openStr(key, "dm", shortBlob, nullptr) == ezhist::OpenResult::TooShort);
    auto cut = std::vector<uint8_t>(blob.begin(), blob.end() - 1);
    CHECK(openStr(key, "dm", cut, nullptr) == ezhist::OpenResult::AuthFailed);
    // Wrong key (other identity) and wrong store name.
    CHECK(openStr(key2, "dm", blob, nullptr) == ezhist::OpenResult::AuthFailed);
    CHECK(openStr(key, "ch/dm", blob, nullptr) == ezhist::OpenResult::AuthFailed);
    // Name bounds.
    std::string longName(ezhist::kMaxNameLen + 1, 'a');
    CHECK(openStr(key, longName.c_str(), blob, nullptr) == ezhist::OpenResult::BadName);
    uint8_t nonce[12] = {0}, o[64];
    CHECK(!ezhist::seal(key, "", 0, nonce, (const uint8_t*)"x", 1, o));
}

int main() {
    testHkdfRfc5869();
    testFormat();
    if (failures) { std::printf("%d failure(s)\n", failures); return 1; }
    std::printf("history_seal: all tests passed\n");
    return 0;
}
