// Host tests for src/home/mesh_link_proto.*: mailbox sync between home
// nodes over the mesh (frames, auth and replay, fragmentation, the
// fallback decision and id-list reconciliation).
// Build and run with tools/tests/home_link/run.sh.
#include <openssl/hmac.h>
#include <openssl/sha.h>

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <set>
#include <vector>

#include "home/link_proto.h"
#include "home/mesh_link_proto.h"

static int g_failures = 0;
#define CHECK(cond)                                                                       \
    do {                                                                                  \
        if (!(cond)) {                                                                    \
            fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #cond);      \
            g_failures++;                                                                 \
        }                                                                                 \
    } while (0)

static bool hmac(const uint8_t* key, size_t keyLen, const uint8_t* data, size_t len, uint8_t out[32]) {
    unsigned int outLen = 0;
    return HMAC(EVP_sha256(), key, (int)keyLen, data, len, out, &outLen) && outLen == 32;
}

static bool sha(const uint8_t* d, size_t n, uint8_t out[32]) {
    SHA256(d, n, out);
    return true;
}

static const uint8_t kA[8] = {1, 2, 3, 4, 5, 6, 7, 8};
static const uint8_t kB[8] = {9, 10, 11, 12, 13, 14, 15, 16};
static const uint8_t kOwner[8] = {0xAA, 1, 2, 3, 4, 5, 6, 7};

static void meshKey(const char* s, uint8_t key[32]) {
    CHECK(ezmlink::deriveKey(hmac, (const uint8_t*)s, strlen(s), key));
}

static void testKeysDiffer() {
    uint8_t mk[32], lk[32];
    meshKey("correct horse", mk);
    CHECK(ezlink::deriveKey(hmac, (const uint8_t*)"correct horse", 13, lk));
    CHECK(memcmp(mk, lk, 32) != 0);
}

static void testFrames() {
    uint8_t key[32], other[32];
    meshKey("correct horse", key);
    meshKey("wrong secret!", other);
    uint8_t payload[ezmlink::kMaxPayload];
    for (size_t i = 0; i < sizeof(payload); i++) payload[i] = (uint8_t)i;
    uint8_t buf[ezmlink::kMaxFrame];
    ezmlink::Header h{ezmlink::kTypePut, kA, kB, 7, 42};
    size_t n = ezmlink::encode(hmac, key, h, payload, sizeof(payload), buf, sizeof(buf));
    CHECK(n == ezmlink::kMaxFrame);
    CHECK(n <= 184);
    CHECK(buf[0] == 'E' && buf[1] == 'M');
    CHECK(ezmlink::looksLikeFrame(buf, n));
    ezmlink::Frame f;
    CHECK(ezmlink::decode(hmac, key, buf, n, f) == ezmlink::Decode::Ok);
    CHECK(f.type == ezmlink::kTypePut && f.boot == 7 && f.seq == 42);
    CHECK(memcmp(f.sender, kA, 8) == 0 && memcmp(f.receiver, kB, 8) == 0);
    CHECK(f.payloadLen == sizeof(payload) && memcmp(f.payload, payload, sizeof(payload)) == 0);
    // Too large for a RAW_CUSTOM payload.
    uint8_t big[ezmlink::kMaxPayload + 1] = {};
    CHECK(ezmlink::encode(hmac, key, h, big, sizeof(big), buf, sizeof(buf)) == 0);
    // Wrong key, tampering, truncation, wrong magic (admin "EA").
    CHECK(ezmlink::decode(hmac, other, buf, n, f) == ezmlink::Decode::BadTag);
    buf[30] ^= 1;
    CHECK(ezmlink::decode(hmac, key, buf, n, f) == ezmlink::Decode::BadTag);
    buf[30] ^= 1;
    CHECK(ezmlink::decode(hmac, key, buf, 20, f) == ezmlink::Decode::Short);
    CHECK(ezmlink::decode(hmac, key, buf, n - 1, f) == ezmlink::Decode::BadTag);
    buf[1] = 'A';
    CHECK(!ezmlink::looksLikeFrame(buf, n));
    CHECK(ezmlink::decode(hmac, key, buf, n, f) == ezmlink::Decode::BadMagic);
    buf[1] = 'M';
    buf[2] = 2;
    CHECK(ezmlink::decode(hmac, key, buf, n, f) == ezmlink::Decode::BadVersion);
    // A LAN frame never verifies as a mesh frame.
    uint8_t lk[32];
    CHECK(ezlink::deriveKey(hmac, (const uint8_t*)"correct horse", 13, lk));
    buf[2] = 1;
    size_t m = ezmlink::encode(hmac, lk, h, payload, 10, buf, sizeof(buf));
    CHECK(ezmlink::decode(hmac, key, buf, m, f) == ezmlink::Decode::BadTag);
}

static void testReplay() {
    ezmlink::Replay r;
    bool adopted;
    CHECK(r.check(5, 1, adopted) == ezmlink::Replay::Verdict::Ok && adopted);
    CHECK(r.check(5, 1, adopted) == ezmlink::Replay::Verdict::Replay);
    CHECK(r.check(5, 3, adopted) == ezmlink::Replay::Verdict::Ok && !adopted);
    CHECK(r.check(5, 2, adopted) == ezmlink::Replay::Verdict::Ok);
    CHECK(r.check(5, 2, adopted) == ezmlink::Replay::Verdict::Replay);
    // Peer rebooted: new boot counter, sequence restarts.
    CHECK(r.check(6, 1, adopted) == ezmlink::Replay::Verdict::Ok && adopted);
    // Frames of the previous boot are refused for good.
    CHECK(r.check(5, 100, adopted) == ezmlink::Replay::Verdict::OldBoot);
    // Restored from NVS after our own reboot.
    ezmlink::Replay r2;
    r2.restore(6);
    CHECK(r2.check(5, 9, adopted) == ezmlink::Replay::Verdict::OldBoot);
    CHECK(r2.check(6, 9, adopted) == ezmlink::Replay::Verdict::Ok && !adopted);
}

static void testBucket() {
    ezmlink::MinuteBucket b(6, 3);
    CHECK(b.take(1000) && b.take(1000) && b.take(1000));
    CHECK(!b.take(1000));
    CHECK(!b.take(10999));  // one token per 10 s
    CHECK(b.take(11000));
    CHECK(!b.canTake(11000));
    // Never more than the burst saved up.
    CHECK(b.canTake(3000000, 3) && !b.canTake(3000000, 4));
    // millis() wrap.
    ezmlink::MinuteBucket w(6, 1);
    CHECK(w.take(0xFFFFF000u));
    CHECK(w.take(0xFFFFF000u + 10000));
}

static void testFragmentation() {
    uint8_t put[ezmlink::kMaxPutPayload];
    for (size_t i = 0; i < sizeof(put); i++) put[i] = (uint8_t)(i * 7);
    ezmlink::Piece pieces[ezmlink::kMaxParts];
    // Small entry: one MBOX_PUT.
    CHECK(ezmlink::splitPut(put, 100, 1, pieces) == 1 && pieces[0].type == ezmlink::kTypePut &&
          pieces[0].len == 100);
    CHECK(ezmlink::splitPut(put, ezmlink::kMaxPayload, 1, pieces) == 1);
    CHECK(ezmlink::splitPut(put, ezmlink::kPutHdr, 1, pieces) == 0);
    CHECK(ezmlink::splitPut(put, ezmlink::kMaxPutPayload + 1, 1, pieces) == 0);
    // Largest entry: two parts, each fits a frame.
    for (size_t len : {ezmlink::kMaxPayload + 1, ezmlink::kMaxPutPayload}) {
        CHECK(ezmlink::splitPut(put, len, 9, pieces) == 2);
        CHECK(pieces[0].type == ezmlink::kTypePart && pieces[1].type == ezmlink::kTypePart);
        CHECK(pieces[0].len <= ezmlink::kMaxPayload && pieces[1].len <= ezmlink::kMaxPayload);
        uint8_t out[2 * ezmlink::kPartChunk];
        size_t outLen = 0;
        // Out of order delivery.
        ezmlink::Reassembler r;
        CHECK(!r.add(pieces[1].data, pieces[1].len, 0, out, outLen));
        CHECK(r.add(pieces[0].data, pieces[0].len, 10, out, outLen));
        CHECK(outLen == len && memcmp(out, put, len) == 0);
        // Duplicate part after completion starts a new transfer, not a result.
        CHECK(!r.add(pieces[0].data, pieces[0].len, 20, out, outLen));
    }
    // Timeout: second part too late.
    CHECK(ezmlink::splitPut(put, 200, 3, pieces) == 2);
    ezmlink::Reassembler r;
    uint8_t out[2 * ezmlink::kPartChunk];
    size_t outLen = 0;
    CHECK(!r.add(pieces[0].data, pieces[0].len, 0, out, outLen));
    CHECK(!r.add(pieces[1].data, pieces[1].len, ezmlink::Reassembler::kTimeoutMs + 1, out, outLen));
    CHECK(r.dropped() == 1);
    // A new transfer id replaces an unfinished one.
    ezmlink::Piece other[2];
    CHECK(ezmlink::splitPut(put + 1, 200, 4, other) == 2);
    ezmlink::Reassembler r2;
    CHECK(!r2.add(pieces[0].data, pieces[0].len, 0, out, outLen));
    CHECK(!r2.add(other[1].data, other[1].len, 1, out, outLen));
    CHECK(r2.add(other[0].data, other[0].len, 2, out, outLen) && outLen == 200 &&
          memcmp(out, put + 1, 200) == 0);
    // Malformed parts.
    uint8_t bad[5] = {1, 2, 2, 0, 0};  // index >= count
    CHECK(!r2.add(bad, sizeof(bad), 3, out, outLen));
    uint8_t bad2[5] = {1, 0, 3, 0, 0};  // more than 2 parts
    CHECK(!r2.add(bad2, sizeof(bad2), 3, out, outLen));
}

static void testFallback() {
    using ezmlink::Mode;
    ezmlink::FallbackInput in{};
    in.meshEnabled = true;
    in.peerKnown = true;
    in.lanUsable = true;
    in.listed = true;
    in.now = 1000;
    in.lanLastRx = 1000;
    in.lanLive = true;
    CHECK(ezmlink::decide(in) == Mode::Lan);
    in.meshEnabled = false;
    CHECK(ezmlink::decide(in) == Mode::Off);
    in.meshEnabled = true;
    in.peerKnown = false;
    CHECK(ezmlink::decide(in) == Mode::Off);
    in.peerKnown = true;
    // LAN goes quiet: queue first.
    in.lanLive = false;
    in.now = 1000 + 60000;
    CHECK(ezmlink::decide(in) == Mode::Grace);
    // 5 min quiet but still in mDNS and WiFi up: keep waiting.
    in.now = 1000 + ezmlink::kQuietMs;
    CHECK(ezmlink::decide(in) == Mode::Grace);
    // ...unless WiFi is down / the test switch is on, or mDNS lost it.
    in.lanUsable = false;
    CHECK(ezmlink::decide(in) == Mode::Mesh);
    in.lanUsable = true;
    in.listed = false;
    CHECK(ezmlink::decide(in) == Mode::Mesh);
    in.listed = true;
    // 10 min quiet: mesh regardless.
    in.now = 1000 + ezmlink::kHardQuietMs;
    CHECK(ezmlink::decide(in) == Mode::Mesh);
    // Back as soon as LAN frames arrive.
    in.lanLive = true;
    in.lanLastRx = in.now;
    CHECK(ezmlink::decide(in) == Mode::Lan);
    // Never heard since boot: counted from `since`.
    in.lanLive = false;
    in.lanLastRx = 0;
    in.since = 0;
    in.now = ezmlink::kHardQuietMs - 1;
    CHECK(ezmlink::decide(in) == Mode::Grace);
    in.now = ezmlink::kHardQuietMs;
    CHECK(ezmlink::decide(in) == Mode::Mesh);
    // Live but LAN switched off locally (lanoff): not LAN.
    in.lanLive = true;
    in.lanUsable = false;
    in.lanLastRx = in.now;
    CHECK(ezmlink::decide(in) == Mode::Grace);
}

static void testPending() {
    ezmlink::Pending p;
    CHECK(p.empty());
    p.put(1);
    p.put(1);
    p.put(2);
    CHECK(p.size() == 2);
    p.del(2);  // a delete cancels the queued put
    CHECK(p.size() == 2);
    auto d = p.takeDels(10);
    CHECK(d.size() == 1 && d[0] == 2);
    uint32_t id;
    CHECK(p.takePut(id) && id == 1 && !p.takePut(id));
    for (uint32_t i = 0; i < ezmlink::Pending::kMaxPut + 1; i++) p.put(100 + i);
    CHECK(p.overflow());
    p.clear();
    CHECK(p.empty());
    for (uint32_t i = 0; i < 40; i++) p.del(i);
    CHECK(p.takeDels(ezmlink::kDelMaxIds).size() == ezmlink::kDelMaxIds);
    CHECK(p.takeDels(ezmlink::kDelMaxIds).size() == 40 - ezmlink::kDelMaxIds);
}

struct Node {
    std::set<uint32_t> store;
    ezmlink::Tombstones tomb;
    std::vector<uint32_t> sorted() const { return std::vector<uint32_t>(store.begin(), store.end()); }
};

static bool tombOf(uint32_t id, void* ctx) { return ((Node*)ctx)->tomb.has(id); }

// Sends `from`'s id list to `to` in chunks of `maxIds`; applies the
// resulting puts / deletes to `from` directly (the lossless transport).
static void sendList(Node& from, Node& to, size_t maxIds) {
    auto ids = from.sorted();
    uint32_t cursor = 0;
    for (int guard = 0; guard < 1000; guard++) {
        uint8_t buf[ezlink::kMaxPayload];
        uint32_t next;
        bool last;
        size_t n = ezmlink::encodeIds(kOwner, 0, ids, cursor, maxIds, buf, sizeof(buf), next, last);
        CHECK(n > 0);
        CHECK(n <= (maxIds == ezmlink::kIdsMaxMesh ? ezmlink::kMaxPayload : ezlink::kMaxPayload));
        ezmlink::IdsChunk c;
        CHECK(ezmlink::decodeIds(buf, n, c));
        std::vector<uint32_t> toPut, toDel;
        ezmlink::reconcile(to.sorted(), tombOf, &to, c, toPut, toDel);
        for (uint32_t id : toPut) {
            if (!from.tomb.has(id)) from.store.insert(id);  // onPeerPut refuses tombstoned
        }
        for (uint32_t id : toDel) {
            from.store.erase(id);
            from.tomb.add(id);
        }
        if (last) break;
        cursor = next;
    }
}

static void testReconcile() {
    for (size_t maxIds : {ezmlink::kIdsMaxMesh, ezmlink::kIdsMaxLan, (size_t)1}) {
        Node a, b;
        // Both heard 1..50; a alone 1000..1079 (LAN down meanwhile); b alone
        // 5000; the owner collected 7 and 8 from a, which b missed.
        for (uint32_t i = 1; i <= 50; i++) { a.store.insert(i); b.store.insert(i); }
        for (uint32_t i = 1000; i < 1080; i++) a.store.insert(i);
        b.store.insert(5000);
        b.store.insert(0xFFFFFFFFu);
        for (uint32_t id : {7u, 8u}) { a.store.erase(id); a.tomb.add(id); }
        sendList(a, b, maxIds);
        sendList(b, a, maxIds);
        CHECK(a.store == b.store);
        CHECK(!a.store.count(7) && !b.store.count(8));
        CHECK(a.store.count(5000) && b.store.count(1079) && a.store.count(0xFFFFFFFFu));
        CHECK(a.store.size() == 48 + 80 + 2);
        // Converged: digests match, so the next SUM is quiet.
        uint8_t da[8], db[8];
        ezmlink::digest(sha, a.sorted(), da);
        ezmlink::digest(sha, b.sorted(), db);
        CHECK(memcmp(da, db, 8) == 0);
        // A second round changes nothing (no duplicates).
        sendList(a, b, maxIds);
        sendList(b, a, maxIds);
        CHECK(a.store == b.store && a.store.size() == 130);
    }
    // Empty lists still form a valid chunk covering everything.
    std::vector<uint32_t> none;
    uint8_t buf[64];
    uint32_t next;
    bool last;
    size_t n = ezmlink::encodeIds(kOwner, ezmlink::kIdsFlagAnswer, none, 0, 30, buf, sizeof(buf), next, last);
    ezmlink::IdsChunk c;
    CHECK(n == ezmlink::kIdsHdr && last && ezmlink::decodeIds(buf, n, c));
    CHECK(c.lo == 0 && c.hi == 0xFFFFFFFFu && c.ids.empty() && (c.flags & ezmlink::kIdsFlagAnswer));
    // Ids outside the declared range are rejected.
    uint8_t bad[ezmlink::kIdsHdr + 4] = {};
    bad[ezmlink::kOwnerLen + 5] = 10;  // hi = 10
    bad[ezmlink::kIdsHdr] = 11;        // id 11 > hi
    CHECK(!ezmlink::decodeIds(bad, sizeof(bad), c));
    // Digest differs when lists differ; empty is all zero.
    uint8_t d1[8], d2[8], z[8] = {};
    ezmlink::digest(sha, {1, 2, 3}, d1);
    ezmlink::digest(sha, {1, 2, 4}, d2);
    CHECK(memcmp(d1, d2, 8) != 0);
    ezmlink::digest(sha, none, d1);
    CHECK(memcmp(d1, z, 8) == 0);
}

static void testTombstones() {
    ezmlink::Tombstones t;
    for (uint32_t i = 0; i < ezmlink::Tombstones::kCap + 10; i++) t.add(i);
    CHECK(t.count() == ezmlink::Tombstones::kCap);
    CHECK(!t.has(0) && !t.has(9) && t.has(10) && t.has(ezmlink::Tombstones::kCap + 9));
}

int main() {
    testKeysDiffer();
    testFrames();
    testReplay();
    testBucket();
    testFragmentation();
    testFallback();
    testPending();
    testReconcile();
    testTombstones();
    if (g_failures) {
        fprintf(stderr, "%d check(s) failed\n", g_failures);
        return 1;
    }
    printf("mesh_link tests passed\n");
    return 0;
}
