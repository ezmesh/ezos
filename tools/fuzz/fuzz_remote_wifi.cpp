// libFuzzer harness for src/remote/wifi_proto.* (WiFi remote control,
// issue #320): the record reassembler, handshake parsers, the sealed
// record open path and the paired-host blob.
//
// Crypto is a stand-in (keyed XOR + additive tag), so the fuzzer can reach
// the post-decrypt paths; the real AES-GCM is covered by
// tools/tests/remote_wifi/.
#include "remote/wifi_proto.h"

#include <cassert>
#include <cstring>

namespace {

bool fakeSha(const uint8_t* d, size_t n, uint8_t out[32]) {
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < n; i++) h = (h ^ d[i]) * 16777619u;
    for (int i = 0; i < 32; i++) out[i] = (uint8_t)(h >> (8 * (i & 3))) ^ (uint8_t)i;
    return true;
}

void tag(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad, size_t aadLen,
         const uint8_t* ct, size_t len, uint8_t out[16]) {
    for (int i = 0; i < 16; i++) out[i] = key[i] ^ nonce[i % 12];
    for (size_t i = 0; i < aadLen; i++) out[i & 15] += aad[i];
    for (size_t i = 0; i < len; i++) out[i & 15] += ct[i];
}

bool fakeEnc(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad, size_t aadLen,
             const uint8_t* pt, size_t ptLen, uint8_t* out) {
    for (size_t i = 0; i < ptLen; i++) out[i] = pt[i] ^ key[i & 15];
    tag(key, nonce, aad, aadLen, out, ptLen, out + ptLen);
    return true;
}

bool fakeDec(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad, size_t aadLen,
             const uint8_t* ct, size_t ctLen, uint8_t* out) {
    if (ctLen < 16) return false;
    size_t len = ctLen - 16;
    uint8_t t[16];
    tag(key, nonce, aad, aadLen, ct, len, t);
    // Accept a zero tag too, so random inputs get past the check sometimes.
    static const uint8_t zero[16] = {};
    if (memcmp(t, ct + len, 16) != 0 && memcmp(zero, ct + len, 16) != 0) return false;
    for (size_t i = 0; i < len; i++) out[i] = ct[i] ^ key[i & 15];
    return true;
}

const ezremote::Crypto kC = {fakeSha, fakeEnc, fakeDec};
ezremote::RecordReader g_reader;
uint8_t g_plain[ezremote::kMaxRecord];
uint8_t g_rec[ezremote::kMaxRecord + 2];

}  // namespace

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    using namespace ezremote;
    if (size < 1) return 0;
    uint8_t chunk = data[0] ? data[0] : 1;
    data++;
    size--;

    HostList hosts;
    if (hosts.deserialize(data, size)) {
        uint8_t blob[kHostBlobLen];
        assert(hosts.serialize(blob) == size && memcmp(blob, data, size) == 0);
    }
    assert(hosts.count() <= kMaxHosts);

    // Stream the input through the reader in `chunk`-sized pieces, like
    // recv() would, and treat the first record as a HELLO, the rest as
    // sealed records.
    uint8_t key[16] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16};
    Channel rx;
    rx.init(&kC, key, true);
    g_reader.reset();
    size_t pos = 0, records = 0;
    while (pos < size && !g_reader.error()) {
        size_t n = size - pos < chunk ? size - pos : chunk;
        size_t used = g_reader.feed(data + pos, n);
        assert(used <= n);
        pos += used;
        if (g_reader.ready()) {
            assert(g_reader.bodyLen() >= 1 && g_reader.bodyLen() <= kMaxRecord);
            if (records++ == 0) {
                HelloC h;
                if (parseHelloC(g_reader.body(), g_reader.bodyLen(), h)) {
                    uint8_t out[kHelloCLen];
                    assert(buildHelloC(h, out, sizeof(out)) == kHelloCLen);
                    assert(memcmp(out, g_reader.body(), kHelloCLen) == 0);
                }
                uint8_t pub[32], nonce[kNonceLen];
                parseHelloS(g_reader.body(), g_reader.bodyLen(), pub, nonce);
            } else {
                size_t plainLen = 0;
                if (rx.open(g_reader.body(), g_reader.bodyLen(), g_plain, plainLen)) {
                    assert(plainLen + kTagLen == g_reader.bodyLen());
                }
            }
            g_reader.next();
        } else if (used == 0) {
            break;
        }
    }

    // Seal / open round trip of the input as plaintext.
    Channel tx, back;
    tx.init(&kC, key, false);
    back.init(&kC, key, false);
    size_t take = size < kMaxPlain ? size : kMaxPlain;
    size_t n = tx.seal(data, take, g_rec, sizeof(g_rec));
    if (take == 0) {
        assert(n == 0);
    } else {
        assert(n == take + kTagLen + 2);
        size_t plainLen = 0;
        assert(back.open(g_rec + 2, n - 2, g_plain, plainLen));
        assert(plainLen == take && memcmp(g_plain, data, take) == 0);
    }
    if (size >= 64) {
        uint32_t code = confirmCode(kC, data, data + size - 32, data + 16, data + 32);
        assert(code < 1000000);
    }
    return 0;
}
