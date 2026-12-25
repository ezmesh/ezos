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
static const uint8_t kReceiver[8] = {9, 10, 11, 12, 13, 14, 15, 16};
static const uint8_t kOther[8] = {17, 18, 19, 20, 21, 22, 23, 24};
static const uint8_t kSessA1[8] = {0xA1, 1, 1, 1, 1, 1, 1, 1};
static const uint8_t kSessA2[8] = {0xA2, 2, 2, 2, 2, 2, 2, 2};
static const uint8_t kSessB1[8] = {0xB1, 1, 1, 1, 1, 1, 1, 1};
static const uint8_t kSessB2[8] = {0xB2, 2, 2, 2, 2, 2, 2, 2};

static void keyFor(const char* secret, uint8_t key[32]) {
    CHECK(ezlink::deriveKey(hmac, (const uint8_t*)secret, strlen(secret), key));
}

static void testKeyDerivation() {
    uint8_t a[32], b[32], expected[32];
    keyFor("correct horse", a);
    keyFor("correct horsf", b);
    CHECK(memcmp(a, b, 32) != 0);
    const char label[] = "ezhome-link-v2";
    hmac((const uint8_t*)"correct horse", 13, (const uint8_t*)label, sizeof(label) - 1, expected);
    CHECK(memcmp(a, expected, 32) == 0);
}

// Encodes a frame and decodes it again (the tag must verify).
static size_t makeFrame(const uint8_t key[32], uint8_t type, const uint8_t* sender,
                        const uint8_t* receiver, const uint8_t* sSess, const uint8_t* rSess,
                        uint32_t seq, const uint8_t* payload, size_t len, uint8_t* buf,
                        ezlink::Frame& f) {
    ezlink::Header h{type, sender, receiver, sSess, rSess, seq};
    size_t n = ezlink::encode(hmac, key, h, payload, len, buf, ezlink::kMaxFrame);
    CHECK(n == ezlink::kHeaderLen + len + ezlink::kTagLen);
    CHECK(ezlink::decode(hmac, key, buf, n, f) == ezlink::Decode::Ok);
    return n;
}

static void helloPayload(uint32_t boot, uint8_t out[40]) {
    memset(out, 0, 40);
    memcpy(out, kSender, 8);
    for (int i = 0; i < 4; i++) out[32 + i] = (uint8_t)(boot >> (8 * i));
    memcpy(out + 36, "home", 4);
}

static void testFrameRoundTrip() {
    uint8_t key[32];
    keyFor("shared secret one", key);
    uint8_t payload[200];
    for (size_t i = 0; i < sizeof(payload); i++) payload[i] = (uint8_t)(i * 7);
    uint8_t buf[ezlink::kMaxFrame];
    ezlink::Frame f;
    size_t n = makeFrame(key, ezlink::kTypePacket, kSender, kReceiver, kSessA1, kSessB1,
                         0x01020304, payload, sizeof(payload), buf, f);
    CHECK(memcmp(buf, "EZHL", 4) == 0 && buf[4] == 2 && buf[5] == ezlink::kTypePacket);
    CHECK(memcmp(buf + 14, kReceiver, 8) == 0 && memcmp(buf + 22, kSessA1, 8) == 0);
    CHECK(buf[38] == 0x04 && buf[41] == 0x01);  // little-endian sequence
    CHECK(f.type == ezlink::kTypePacket);
    CHECK(memcmp(f.sender, kSender, 8) == 0 && memcmp(f.receiver, kReceiver, 8) == 0);
    CHECK(memcmp(f.senderSession, kSessA1, 8) == 0 && memcmp(f.receiverSession, kSessB1, 8) == 0);
    CHECK(f.seq == 0x01020304);
    CHECK(f.payloadLen == sizeof(payload));
    CHECK(memcmp(f.payload, payload, sizeof(payload)) == 0);
    (void)n;

    // Bootstrap HELLO: receiver fields encode as zero.
    uint8_t hp[40];
    helloPayload(7, hp);
    makeFrame(key, ezlink::kTypeHello, kSender, nullptr, kSessA1, nullptr, 1, hp, sizeof(hp), buf, f);
    uint8_t zero[8] = {};
    CHECK(memcmp(f.receiver, zero, 8) == 0 && memcmp(f.receiverSession, zero, 8) == 0);
    uint32_t boot = 0;
    CHECK(ezlink::helloBoot(f, boot) && boot == 7);
}

static void testFrameRejects() {
    uint8_t key[32], other[32];
    keyFor("shared secret one", key);
    keyFor("shared secret two", other);
    uint8_t payload[40] = {9, 9, 9};
    uint8_t buf[ezlink::kMaxFrame];
    ezlink::Frame f;
    size_t n = makeFrame(key, ezlink::kTypePacket, kSender, kReceiver, kSessA1, kSessB1, 7,
                         payload, sizeof(payload), buf, f);

    CHECK(ezlink::decode(hmac, other, buf, n, f) == ezlink::Decode::BadTag);

    // Flipping any bit (including the receiver and session fields) must
    // fail authentication or length validation; nothing may decode as Ok.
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

    // A version 1 frame is refused outright.
    uint8_t v1[ezlink::kMaxFrame];
    memcpy(v1, buf, n);
    v1[4] = 1;
    CHECK(ezlink::decode(hmac, key, v1, n, f) == ezlink::Decode::BadVersion);

    buf[0] = 'X';
    CHECK(ezlink::decode(hmac, key, buf, n, f) == ezlink::Decode::BadMagic);

    // Oversized payload and too-small output buffer are refused.
    ezlink::Header h{2, kSender, kReceiver, kSessA1, kSessB1, 1};
    std::vector<uint8_t> big(ezlink::kMaxPayload + 1, 0);
    CHECK(ezlink::encode(hmac, key, h, big.data(), big.size(), buf, sizeof(buf)) == 0);
    CHECK(ezlink::encode(hmac, key, h, payload, sizeof(payload), buf, 60) == 0);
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

// B is the receiver (id kReceiver); A (kSender) talks to it.
static void testSessionHandshakeAndReplay() {
    using ezlink::Accept;
    uint8_t key[32];
    keyFor("shared secret one", key);
    uint8_t buf[ezlink::kMaxFrame];
    uint8_t hp[40];
    uint8_t pkt[8] = {1, 2, 3, 4, 5};
    ezlink::Frame f;
    ezlink::PeerSession b;  // B's state for A

    // Bootstrap HELLO only prompts an answer; nothing is adopted.
    helloPayload(1, hp);
    makeFrame(key, 1, kSender, nullptr, kSessA1, nullptr, 1, hp, sizeof(hp), buf, f);
    CHECK(b.check(f, kReceiver, kSessB1) == Accept::Bootstrap);
    CHECK(!b.adopted());

    // Data before an addressed HELLO is refused.
    makeFrame(key, 2, kSender, kReceiver, kSessA1, kSessB1, 2, pkt, sizeof(pkt), buf, f);
    CHECK(b.check(f, kReceiver, kSessB1) == Accept::NoSession);

    // Addressed HELLO adopts A's session; data then flows once per seq.
    makeFrame(key, 1, kSender, kReceiver, kSessA1, kSessB1, 3, hp, sizeof(hp), buf, f);
    CHECK(b.check(f, kReceiver, kSessB1) == Accept::Ok);
    CHECK(b.adopted() && b.boot() == 1 && memcmp(b.session(), kSessA1, 8) == 0);
    ezlink::Frame data1;
    uint8_t data1Buf[ezlink::kMaxFrame];
    makeFrame(key, 2, kSender, kReceiver, kSessA1, kSessB1, 4, pkt, sizeof(pkt), data1Buf, data1);
    CHECK(b.check(data1, kReceiver, kSessB1) == Accept::Ok);
    CHECK(b.check(data1, kReceiver, kSessB1) == Accept::Replay);
    ezlink::Frame hello1;
    uint8_t hello1Buf[ezlink::kMaxFrame];
    makeFrame(key, 1, kSender, kReceiver, kSessA1, kSessB1, 5, hp, sizeof(hp), hello1Buf, hello1);
    CHECK(b.check(hello1, kReceiver, kSessB1) == Accept::Ok);

    // A frame meant for another node is refused even with a valid tag.
    makeFrame(key, 2, kSender, kOther, kSessA1, kSessB1, 6, pkt, sizeof(pkt), buf, f);
    CHECK(b.check(f, kReceiver, kSessB1) == Accept::WrongReceiver);

    // A reboots (boot 2, new session). Its new HELLO is adopted; frames
    // and HELLOs from the old session are refused from then on.
    helloPayload(2, hp);
    makeFrame(key, 1, kSender, kReceiver, kSessA2, kSessB1, 1, hp, sizeof(hp), buf, f);
    CHECK(b.check(f, kReceiver, kSessB1) == Accept::Ok);
    CHECK(b.boot() == 2);
    CHECK(b.check(data1, kReceiver, kSessB1) == Accept::NoSession);
    CHECK(b.check(hello1, kReceiver, kSessB1) == Accept::OldSession);
    CHECK(b.boot() == 2 && memcmp(b.session(), kSessA2, 8) == 0);
    makeFrame(key, 2, kSender, kReceiver, kSessA2, kSessB1, 2, pkt, sizeof(pkt), buf, f);
    CHECK(b.check(f, kReceiver, kSessB1) == Accept::Ok);  // seq restarts per session

    // B reboots: state is gone and its session changed. Every frame
    // recorded before is addressed to the old session.
    ezlink::PeerSession b2;
    CHECK(b2.check(data1, kReceiver, kSessB2) == Accept::StaleSession);
    CHECK(b2.check(hello1, kReceiver, kSessB2) == Accept::StaleSession);
    CHECK(b2.check(f, kReceiver, kSessB2) == Accept::StaleSession);
    CHECK(!b2.adopted());
    // A learns the new session from B's answer and resumes.
    makeFrame(key, 1, kSender, kReceiver, kSessA2, kSessB2, 3, hp, sizeof(hp), buf, f);
    CHECK(b2.check(f, kReceiver, kSessB2) == Accept::Ok);

    // Short HELLO payloads are refused.
    makeFrame(key, 1, kSender, kReceiver, kSessA1, kSessB2, 9, hp, 20, buf, f);
    CHECK(b2.check(f, kReceiver, kSessB2) == Accept::Malformed);
    b2.reset();
    CHECK(!b2.adopted());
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
    testSessionHandshakeAndReplay();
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
