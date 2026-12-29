// Host tests for src/remote/wifi_proto.* (issue #320).
// Build and run with tools/tests/remote_wifi/run.sh.
#include <openssl/evp.h>
#include <openssl/sha.h>

#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "remote/wifi_proto.h"

static int g_failures = 0;
#define CHECK(cond)                                                          \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, \
                    #cond);                                                  \
            g_failures++;                                                    \
        }                                                                    \
    } while (0)

static bool sha256(const uint8_t* d, size_t n, uint8_t out[32]) {
    SHA256(d, n, out);
    return true;
}

static bool gcmEnc(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad,
                   size_t aadLen, const uint8_t* pt, size_t ptLen, uint8_t* out) {
    EVP_CIPHER_CTX* c = EVP_CIPHER_CTX_new();
    int n = 0;
    bool ok = EVP_EncryptInit_ex(c, EVP_aes_128_gcm(), nullptr, key, nonce) &&
              EVP_EncryptUpdate(c, nullptr, &n, aad, (int)aadLen) &&
              EVP_EncryptUpdate(c, out, &n, pt, (int)ptLen) &&
              EVP_EncryptFinal_ex(c, out + n, &n) &&
              EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_GCM_GET_TAG, 16, out + ptLen);
    EVP_CIPHER_CTX_free(c);
    return ok;
}

static bool gcmDec(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad,
                   size_t aadLen, const uint8_t* ct, size_t ctLen, uint8_t* out) {
    if (ctLen < 16) return false;
    EVP_CIPHER_CTX* c = EVP_CIPHER_CTX_new();
    int n = 0;
    size_t len = ctLen - 16;
    bool ok = EVP_DecryptInit_ex(c, EVP_aes_128_gcm(), nullptr, key, nonce) &&
              EVP_DecryptUpdate(c, nullptr, &n, aad, (int)aadLen) &&
              EVP_DecryptUpdate(c, out, &n, ct, (int)len) &&
              EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_GCM_SET_TAG, 16, (void*)(ct + len)) &&
              EVP_DecryptFinal_ex(c, out + n, &n) > 0;
    EVP_CIPHER_CTX_free(c);
    return ok;
}

static const ezremote::Crypto kC = {sha256, gcmEnc, gcmDec};
using namespace ezremote;

static std::string hex(const uint8_t* p, size_t n) {
    std::string s;
    char b[3];
    for (size_t i = 0; i < n; i++) { snprintf(b, 3, "%02x", p[i]); s += b; }
    return s;
}

// Known-answer vectors shared with test_wifi_py.py, so the Python host
// transport and the firmware agree byte for byte.
static void testKnownAnswer() {
    uint8_t shared[32], host[32], dev[32], cn[16], sn[16];
    for (int i = 0; i < 32; i++) shared[i] = (uint8_t)i;
    memset(host, 0x11, 32);
    memset(dev, 0x22, 32);
    memset(cn, 0x33, 16);
    memset(sn, 0x44, 16);
    SessionKeys k;
    CHECK(deriveKeys(kC, shared, host, dev, cn, sn, k));
    CHECK(hex(k.c2s, 16) == "ddc4b8c318adc8c6809693722fd7f2d2");
    CHECK(hex(k.s2c, 16) == "5b437a6dc6b822d43ca1809f82ad8b95");
    Channel tx;
    tx.init(&kC, k.c2s, true);
    uint8_t ping[3] = {1, 0, 0}, out[64];
    size_t n = tx.seal(ping, 3, out, sizeof(out));
    CHECK(hex(out, n) == "13000c15ba5f982bd5333a52323ead0aa7cea553fc");
    n = tx.seal(ping, 3, out, sizeof(out));
    CHECK(hex(out, n) == "1300db2d838a0a68d08d5ab24991571acd212f78bf");
    Channel stx;
    stx.init(&kC, k.s2c, false);
    n = stx.seal((const uint8_t*)"PONG", 4, out, sizeof(out));
    CHECK(hex(out, n) == "14007f51b4934b5f8a155e1ce66a982dd722b4af56c5");
    uint8_t reveal[16], commit[16];
    memset(reveal, 0x55, 16);
    CHECK(pairCommit(kC, reveal, commit));
    CHECK(hex(commit, 16) == "453a5aeb5167d3d240e06dee3b04ef12");
    CHECK(confirmCode(kC, dev, host, sn, reveal) == 528753);
    sn[0] ^= 1;
    CHECK(confirmCode(kC, dev, host, sn, reveal) != 528753);
}

static void testRecordLayer() {
    uint8_t key[16];
    memset(key, 9, 16);
    Channel tx, rx;
    tx.init(&kC, key, true);
    rx.init(&kC, key, true);
    std::vector<uint8_t> stream;
    static uint8_t rec[kMaxRecord + 2];
    std::vector<uint8_t> big(kMaxPlain + 1, 0xAB);
    size_t sizes[3] = {10, kMaxPlain, 12};
    for (int i = 0; i < 3; i++) {
        size_t n = tx.seal(big.data(), sizes[i], rec, sizeof(rec));
        CHECK(n > 0);
        stream.insert(stream.end(), rec, rec + n);
    }
    CHECK(tx.seal(big.data(), kMaxPlain + 1, rec, sizeof(rec)) == 0);
    // Fed one byte at a time, records must come out whole and in order.
    static RecordReader rd;
    static uint8_t plain[kMaxRecord];
    size_t got = 0, pos = 0;
    while (pos < stream.size()) {
        pos += rd.feed(&stream[pos], 1);
        if (rd.ready()) {
            size_t pl = 0;
            CHECK(rx.open(rd.body(), rd.bodyLen(), plain, pl));
            CHECK(got < 3 && pl == sizes[got]);
            got++;
            rd.next();
        }
    }
    CHECK(got == 3);

    // Replay: the same record again fails (the counter moved on) and the
    // channel stays dead even for the valid next record.
    Channel a, b;
    a.init(&kC, key, true);
    b.init(&kC, key, true);
    uint8_t r1[64], r2[64];
    size_t n1 = a.seal((const uint8_t*)"one", 3, r1, sizeof(r1));
    size_t n2 = a.seal((const uint8_t*)"two", 3, r2, sizeof(r2));
    size_t pl = 0;
    CHECK(b.open(r1 + 2, n1 - 2, plain, pl));
    CHECK(!b.open(r1 + 2, n1 - 2, plain, pl));
    CHECK(!b.open(r2 + 2, n2 - 2, plain, pl));

    // Reordered and modified records fail.
    Channel c;
    c.init(&kC, key, true);
    CHECK(!c.open(r2 + 2, n2 - 2, plain, pl));
    Channel d;
    d.init(&kC, key, true);
    r1[5] ^= 1;
    CHECK(!d.open(r1 + 2, n1 - 2, plain, pl));

    // Wrong direction or wrong key fails.
    Channel e, f;
    e.init(&kC, key, false);
    uint8_t r3[64];
    size_t n3 = e.seal((const uint8_t*)"x", 1, r3, sizeof(r3));
    f.init(&kC, key, true);
    CHECK(!f.open(r3 + 2, n3 - 2, plain, pl));
    uint8_t key2[16];
    memset(key2, 8, 16);
    Channel g, h;
    g.init(&kC, key2, true);
    h.init(&kC, key, true);
    n3 = g.seal((const uint8_t*)"x", 1, r3, sizeof(r3));
    CHECK(!h.open(r3 + 2, n3 - 2, plain, pl));

    // A zero or oversize length is a reader error.
    static RecordReader z, o;
    uint8_t zero[2] = {0, 0};
    z.feed(zero, 2);
    CHECK(z.error());
    uint8_t over[2] = {(uint8_t)((kMaxRecord + 1) & 0xFF), (uint8_t)((kMaxRecord + 1) >> 8)};
    o.feed(over, 2);
    CHECK(o.error());
}

static void testHello() {
    HelloC h = {};
    h.mode = kModePair;
    memset(h.hostPub, 5, 32);
    memset(h.nonce, 6, 16);
    uint8_t buf[64];
    size_t n = buildHelloC(h, buf, sizeof(buf));
    CHECK(n == kHelloCLen);
    HelloC p;
    CHECK(parseHelloC(buf, n, p) && p.mode == kModePair && p.hostPub[31] == 5);
    CHECK(!parseHelloC(buf, n - 1, p));
    buf[4] = 7;
    CHECK(!parseHelloC(buf, n, p));
    buf[4] = 0;
    buf[1] = 'X';
    CHECK(!parseHelloC(buf, n, p));
    uint8_t dev[32], nonce[16], dp[32], np[16];
    memset(dev, 1, 32);
    memset(nonce, 2, 16);
    n = buildHelloS(dev, nonce, buf, sizeof(buf));
    CHECK(n == kHelloSLen && parseHelloS(buf, n, dp, np) && dp[0] == 1 && np[15] == 2);
}

static void testHosts() {
    HostList l;
    uint8_t k[32];
    for (int i = 0; i < 5; i++) {
        memset(k, i + 1, 32);
        CHECK(l.add(k) == (i < 4));
    }
    CHECK(l.count() == 4);
    memset(k, 1, 32);
    CHECK(l.add(k) && l.count() == 4);
    uint8_t blob[kHostBlobLen];
    size_t n = l.serialize(blob);
    HostList m;
    CHECK(m.deserialize(blob, n) && m.count() == 4 && m.contains(k));
    CHECK(m.remove(0) && !m.contains(k) && m.count() == 3);
    CHECK(!m.remove(3));
    CHECK(!m.deserialize(blob, n - 1) && m.count() == 0);
    blob[0] = 5;
    CHECK(!m.deserialize(blob, kHostBlobLen));
}

static void testLan() {
    auto ip = [](int a, int b, int c, int d) {
        return (uint32_t)a << 24 | (uint32_t)b << 16 | (uint32_t)c << 8 | (uint32_t)d;
    };
    CHECK(isLanAddress(ip(10, 1, 2, 3)));
    CHECK(isLanAddress(ip(172, 16, 0, 1)));
    CHECK(isLanAddress(ip(172, 31, 255, 1)));
    CHECK(!isLanAddress(ip(172, 32, 0, 1)));
    CHECK(isLanAddress(ip(192, 168, 1, 20)));
    CHECK(isLanAddress(ip(169, 254, 3, 4)));
    CHECK(!isLanAddress(ip(8, 8, 8, 8)));
    CHECK(!isLanAddress(ip(100, 64, 0, 1)));
    CHECK(!isLanAddress(ip(127, 0, 0, 1)));
}

int main() {
    testKnownAnswer();
    testRecordLayer();
    testHello();
    testHosts();
    testLan();
    if (g_failures) {
        fprintf(stderr, "%d check(s) failed\n", g_failures);
        return 1;
    }
    printf("remote_wifi: all C++ tests passed\n");
    return 0;
}
