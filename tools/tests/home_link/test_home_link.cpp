// Host tests for src/home/link_proto.* and src/mesh/relay_logic.h.
// Build and run with tools/tests/home_link/run.sh.
#include <openssl/hmac.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "home/link_proto.h"
#include "mesh/relay_logic.h"

static int g_failures = 0;
#define CHECK(cond)                                                          \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, \
                    #cond);                                                  \
            g_failures++;                                                    \
        }                                                                    \
    } while (0)

static bool hmac(const uint8_t* key, size_t keyLen, const uint8_t* data, size_t len,
                 uint8_t out[32]) {
    unsigned int outLen = 0;
    return HMAC(EVP_sha256(), key, (int)keyLen, data, len, out, &outLen) && outLen == 32;
}

static const uint8_t kSender[8] = {1, 2, 3, 4, 5, 6, 7, 8};

static void keyFor(const char* secret, uint8_t key[32]) {
    CHECK(ezlink::deriveKey(hmac, (const uint8_t*)secret, strlen(secret), key));
}

static void testKeyDerivation() {
    uint8_t a[32], b[32], expected[32];
    keyFor("correct horse", a);
    keyFor("correct horsf", b);
    CHECK(memcmp(a, b, 32) != 0);
    const char label[] = "ezhome-link-v1";
    hmac((const uint8_t*)"correct horse", 13, (const uint8_t*)label, sizeof(label) - 1, expected);
    CHECK(memcmp(a, expected, 32) == 0);
}

static void testFrameRoundTrip() {
    uint8_t key[32];
    keyFor("shared secret one", key);
    uint8_t payload[200];
    for (size_t i = 0; i < sizeof(payload); i++) payload[i] = (uint8_t)(i * 7);
    uint8_t buf[ezlink::kMaxFrame];
    size_t n = ezlink::encode(hmac, key, ezlink::kTypePacket, kSender, 0x01020304, payload,
                              sizeof(payload), buf, sizeof(buf));
    CHECK(n == ezlink::kHeaderLen + sizeof(payload) + ezlink::kTagLen);
    CHECK(memcmp(buf, "EZHL", 4) == 0 && buf[4] == 1 && buf[5] == ezlink::kTypePacket);
    CHECK(buf[14] == 0x04 && buf[17] == 0x01);  // little-endian sequence

    ezlink::Frame f;
    CHECK(ezlink::decode(hmac, key, buf, n, f) == ezlink::Decode::Ok);
    CHECK(f.type == ezlink::kTypePacket);
    CHECK(memcmp(f.sender, kSender, 8) == 0);
    CHECK(f.seq == 0x01020304);
    CHECK(f.payloadLen == sizeof(payload));
    CHECK(memcmp(f.payload, payload, sizeof(payload)) == 0);

    // Empty payload is legal (HELLO-like control frames).
    n = ezlink::encode(hmac, key, ezlink::kTypeHello, kSender, 1, nullptr, 0, buf, sizeof(buf));
    CHECK(n == ezlink::kHeaderLen + ezlink::kTagLen);
    CHECK(ezlink::decode(hmac, key, buf, n, f) == ezlink::Decode::Ok && f.payloadLen == 0);
}

static void testFrameRejects() {
    uint8_t key[32], other[32];
    keyFor("shared secret one", key);
    keyFor("shared secret two", other);
    uint8_t payload[40] = {9, 9, 9};
    uint8_t buf[ezlink::kMaxFrame];
    size_t n = ezlink::encode(hmac, key, ezlink::kTypePacket, kSender, 7, payload,
                              sizeof(payload), buf, sizeof(buf));
    ezlink::Frame f;

    CHECK(ezlink::decode(hmac, other, buf, n, f) == ezlink::Decode::BadTag);

    // Flipping any bit after the version byte must fail authentication or
    // length validation; nothing may decode as Ok.
    for (size_t i = 0; i < n; i++) {
        for (int bit = 0; bit < 8; bit++) {
            uint8_t copy[ezlink::kMaxFrame];
            memcpy(copy, buf, n);
            copy[i] ^= (uint8_t)(1 << bit);
            CHECK(ezlink::decode(hmac, key, copy, n, f) != ezlink::Decode::Ok);
        }
    }
    CHECK(ezlink::decode(hmac, key, buf, n - 1, f) == ezlink::Decode::BadLength);
    CHECK(ezlink::decode(hmac, key, buf, 10, f) == ezlink::Decode::Short);
    uint8_t longer[ezlink::kMaxFrame + 1];
    memcpy(longer, buf, n);
    longer[n] = 0;
    CHECK(ezlink::decode(hmac, key, longer, n + 1, f) == ezlink::Decode::BadLength);

    buf[0] = 'X';
    CHECK(ezlink::decode(hmac, key, buf, n, f) == ezlink::Decode::BadMagic);

    // Oversized payload and too-small output buffer are refused.
    std::vector<uint8_t> big(ezlink::kMaxPayload + 1, 0);
    CHECK(ezlink::encode(hmac, key, 2, kSender, 1, big.data(), big.size(), buf, sizeof(buf)) == 0);
    CHECK(ezlink::encode(hmac, key, 2, kSender, 1, payload, sizeof(payload), buf, 30) == 0);
}

static void testReplayWindow() {
    ezlink::ReplayWindow w;
    CHECK(w.accept(100));
    CHECK(!w.accept(100));          // exact replay
    CHECK(w.accept(101));
    CHECK(w.accept(105));
    CHECK(w.accept(103));           // late but inside the window, once
    CHECK(!w.accept(103));
    CHECK(w.accept(102));
    CHECK(!w.accept(105 - 64));     // older than the window
    CHECK(w.accept(105 - 63));      // oldest slot still inside
    CHECK(w.accept(1000));          // big jump clears history
    CHECK(!w.accept(105));
    CHECK(w.accept(999));
    CHECK(!w.accept(999));
    w.reset();
    CHECK(w.accept(5));             // fresh window after reset
}

// After a reboot the restored floor rejects everything captured before it.
static void testReplayFloor() {
    ezlink::ReplayWindow w;
    w.setFloor(5000);
    CHECK(!w.accept(10));
    CHECK(!w.accept(5000));
    CHECK(w.accept(6024) && !w.accept(6024));
    CHECK(w.started() && w.highest() == 6024);
    CHECK(!w.accept(4999));
    w.reset();
    CHECK(w.accept(1));
}

static void testTokenBucket() {
    ezlink::TokenBucket b(3, 5);
    uint32_t t = 1000;
    int taken = 0;
    for (int i = 0; i < 20; i++) taken += b.take(t) ? 1 : 0;
    CHECK(taken == 5);              // burst
    CHECK(!b.take(t + 100));        // 0.3 token refilled: still empty
    CHECK(b.take(t + 340));         // >= 1 token after ~333 ms
    CHECK(!b.take(t + 340));
    // A long idle period refills only up to the burst.
    taken = 0;
    for (int i = 0; i < 20; i++) taken += b.take(t + 60000) ? 1 : 0;
    CHECK(taken == 5);

    // millis() wrap-around.
    ezlink::TokenBucket w(3, 2);
    CHECK(w.take(0xFFFFFF00u));
    CHECK(w.take(0xFFFFFF00u));
    CHECK(!w.take(0xFFFFFF00u));
    CHECK(w.take(0x00000200u));     // 0x300 ms later across the wrap
}

static void makeKey(uint8_t key[relay::kKeyLen], uint32_t v) {
    memset(key, 0, relay::kKeyLen);
    memcpy(key, &v, sizeof(v));
}

static void testSeenTable() {
    relay::SeenTable<4> seen;
    uint8_t k[8];
    makeKey(k, 0);                  // all-zero key must not match an empty slot
    CHECK(!seen.contains(k));
    CHECK(!seen.checkAndMark(k));
    CHECK(seen.checkAndMark(k));

    for (uint32_t i = 1; i <= 3; i++) {
        makeKey(k, i);
        CHECK(!seen.checkAndMark(k));
    }
    // Same key arriving again (RF after LAN, or LAN after RF) is a duplicate.
    makeKey(k, 2);
    CHECK(seen.checkAndMark(k));
    // A fifth distinct key evicts the oldest (key 0).
    makeKey(k, 4);
    CHECK(!seen.checkAndMark(k));
    makeKey(k, 0);
    CHECK(!seen.contains(k));
    makeKey(k, 1);
    CHECK(seen.contains(k));
}

static void testDelayedQueueSuppression() {
    relay::DelayedTxQueue<4, 32> q;
    uint8_t ka[8], kb[8];
    makeKey(ka, 0xA);
    makeKey(kb, 0xB);
    const uint8_t pa[3] = {1, 2, 3};
    const uint8_t pb[2] = {4, 5};
    uint8_t out[32];
    size_t len = 0;

    // LAN packet A queued with a 1 s delay; not transmitted early.
    CHECK(q.push(ka, pa, sizeof(pa), 1000, 1000));
    CHECK(q.push(kb, pb, sizeof(pb), 1000, 1200));
    CHECK(!q.popDue(1999, out, len));

    // A is heard over RF during the delay: suppressed, B unaffected.
    CHECK(q.cancel(ka) == 1);
    CHECK(q.cancel(ka) == 0);
    CHECK(q.cancelledCount() == 1);
    CHECK(!q.popDue(2100, out, len));
    CHECK(q.popDue(2200, out, len) && len == 2 && out[0] == 4);
    CHECK(q.size() == 0);

    // Not heard during the delay: transmitted once.
    CHECK(q.push(ka, pa, sizeof(pa), 3000, 500));
    CHECK(q.popDue(3500, out, len) && len == 3);
    CHECK(!q.popDue(3600, out, len));

    // Entries that sit past the maximum age are dropped, not sent.
    CHECK(q.push(ka, pa, sizeof(pa), 4000, 100));
    CHECK(!q.popDue(4000 + relay::DelayedTxQueue<4, 32>::kMaxAgeMs + 1, out, len));
    CHECK(q.expiredCount() == 1 && q.size() == 0);

    // Capacity and length limits.
    for (int i = 0; i < 4; i++) CHECK(q.push(kb, pb, sizeof(pb), 0, 10));
    CHECK(!q.push(kb, pb, sizeof(pb), 0, 10));
    CHECK(q.cancel(kb) == 4);
    uint8_t tooBig[33] = {};
    CHECK(!q.push(ka, tooBig, sizeof(tooBig), 0, 0));
    CHECK(!q.push(ka, tooBig, 0, 0, 0));

    // Delay crossing the millis() wrap.
    CHECK(q.push(ka, pa, sizeof(pa), 0xFFFFFF00u, 0x200));
    CHECK(!q.popDue(0xFFFFFFF0u, out, len));
    CHECK(q.popDue(0x00000100u, out, len) && len == 3);
}

int main() {
    testKeyDerivation();
    testFrameRoundTrip();
    testFrameRejects();
    testReplayWindow();
    testReplayFloor();
    testTokenBucket();
    testSeenTable();
    testDelayedQueueSuppression();
    if (g_failures) {
        fprintf(stderr, "%d check(s) failed\n", g_failures);
        return 1;
    }
    printf("home_link tests passed\n");
    return 0;
}
