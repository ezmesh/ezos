// Host tests for src/home/admin_proto.* and src/home/mailbox_store.*.
// Build and run with tools/tests/home_link/run.sh.
#include <openssl/evp.h>
#include <openssl/sha.h>

#include <cstdio>
#include <cstring>
#include <vector>

#include "home/admin_proto.h"
#include "home/mailbox_store.h"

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

static const ezadmin::Crypto kC = {sha256, gcmEnc, gcmDec};

static void testRequestRoundTrip() {
    uint8_t shared[32], key[16], other[16];
    memset(shared, 7, 32);
    CHECK(ezadmin::deriveKey(kC, shared, key));
    shared[0] ^= 1;
    CHECK(ezadmin::deriveKey(kC, shared, other));
    CHECK(memcmp(key, other, 16) != 0);

    uint8_t to[4] = {1, 2, 3, 4}, from[8] = {9, 9, 9, 9, 9, 9, 9, 9}, nonce[12] = {5};
    const char cmd[] = "txpower 17";
    uint8_t frame[256];
    size_t n = ezadmin::sealRequest(kC, key, to, from, nullptr, 42, nonce, (const uint8_t*)cmd,
                                    strlen(cmd), frame, sizeof(frame));
    CHECK(n == ezadmin::kReqOverhead + strlen(cmd));
    CHECK(ezadmin::frameType(frame, n) == ezadmin::kTypeReq);
    ezadmin::Request r;
    CHECK(ezadmin::parseRequestHeader(frame, n, r));
    CHECK(r.counter == 42 && memcmp(r.to, to, 4) == 0 && memcmp(r.from, from, 8) == 0);
    uint8_t plain[256];
    size_t pl = 0;
    CHECK(ezadmin::openRequest(kC, key, frame, n, plain, pl));
    CHECK(pl == strlen(cmd) && memcmp(plain, cmd, pl) == 0);
    CHECK(!ezadmin::openRequest(kC, other, frame, n, plain, pl));
    // Tampering with the counter (AAD) breaks the tag.
    frame[16] ^= 1;
    CHECK(!ezadmin::openRequest(kC, key, frame, n, plain, pl));
    frame[16] ^= 1;
    frame[n - 1] ^= 1;
    CHECK(!ezadmin::openRequest(kC, key, frame, n, plain, pl));
    CHECK(!ezadmin::parseRequestHeader(frame, 10, r));
}

static void testPairAndResponse() {
    uint8_t key[16] = {3}, pub[32], to[4] = {1, 2, 3, 4}, nonce[12] = {};
    for (int i = 0; i < 32; i++) pub[i] = (uint8_t)(i + 100);
    uint8_t frame[256];
    size_t n = ezadmin::sealRequest(kC, key, to, nullptr, pub, 7, nonce, (const uint8_t*)"pair", 4,
                                    frame, sizeof(frame));
    CHECK(n == ezadmin::kPairOverhead + 4);
    CHECK(n <= ezadmin::kMeshMaxFrame);
    ezadmin::Request r;
    CHECK(ezadmin::parseRequestHeader(frame, n, r));
    CHECK(r.type == ezadmin::kTypePairReq && r.fromPub && memcmp(r.fromPub, pub, 32) == 0);
    CHECK(memcmp(r.from, pub, 8) == 0 && r.counter == 7);

    uint8_t body[] = {ezadmin::kStOk, 'h', 'i'};
    n = ezadmin::sealResponse(kC, key, pub, to, 7, nonce, body, 3, frame, sizeof(frame));
    CHECK(n == ezadmin::kRespOverhead + 3);
    ezadmin::Response resp;
    CHECK(ezadmin::parseResponseHeader(frame, n, resp));
    CHECK(resp.counter == 7 && memcmp(resp.to, pub, 8) == 0);
    uint8_t plain[64];
    size_t pl;
    CHECK(ezadmin::openResponse(kC, key, frame, n, plain, pl) && pl == 3 && plain[1] == 'h');

    // Pairing code: commit-then-reveal vectors shared with tools/home/ezhome.py
    // and lua/services/home_node.lua.
    uint8_t node[32] = {1};
    uint8_t admin[32];
    memset(admin, 7, 32);
    uint8_t nn[ezadmin::kPairNonceLen], nc[ezadmin::kPairNonceLen];
    memset(nn, 0xAA, sizeof(nn));
    memset(nc, 0x55, sizeof(nc));
    CHECK(ezadmin::confirmCode(kC, node, admin, nn, nc) == 500122);
    uint8_t commit[32];
    CHECK(ezadmin::pairCommit(kC, nc, commit));
    static const uint8_t kCommitPrefix[8] = {0x19, 0x2d, 0x48, 0x34, 0x1f, 0xaf, 0x9b, 0x81};
    CHECK(memcmp(commit, kCommitPrefix, 8) == 0);
    // Every input changes the code.
    uint32_t c1 = ezadmin::confirmCode(kC, node, admin, nn, nc);
    nn[0] ^= 1;
    CHECK(c1 != ezadmin::confirmCode(kC, node, admin, nn, nc));
    nn[0] ^= 1;
    nc[15] ^= 1;
    CHECK(c1 != ezadmin::confirmCode(kC, node, admin, nn, nc));
    nc[15] ^= 1;
    admin[31] ^= 1;
    CHECK(c1 != ezadmin::confirmCode(kC, node, admin, nn, nc));
}

static void testAdminList() {
    ezadmin::AdminList l;
    uint8_t a[32] = {1}, b[32] = {2}, c[32] = {2};  // c shares b's 8-byte id
    c[31] = 9;
    CHECK(!l.paired());
    CHECK(l.add(a, ezadmin::kRoleOwner));
    CHECK(l.add(b, ezadmin::kRoleAdmin));
    CHECK(l.add(b, ezadmin::kRoleAdmin));  // idempotent
    CHECK(!l.add(c, ezadmin::kRoleAdmin));
    CHECK(l.count() == 2 && l.owner() && l.owner()->pub[0] == 1);
    ezadmin::AdminEntry* e = l.findById(b);
    CHECK(e && ezadmin::AdminList::acceptCounter(*e, 10));
    CHECK(!ezadmin::AdminList::acceptCounter(*e, 10));
    CHECK(!ezadmin::AdminList::acceptCounter(*e, 9));
    CHECK(ezadmin::AdminList::acceptCounter(*e, 11));

    uint8_t blob[ezadmin::kAdminBlobLen];
    size_t n = l.serialize(blob);
    ezadmin::AdminList m;
    CHECK(m.deserialize(blob, n) && m.count() == 2 && m.findById(b)->counter == 11);
    CHECK(!m.deserialize(blob, n - 1) && m.count() == 0);
    CHECK(!l.removeById(a));  // owner stays
    CHECK(l.removeById(b) && l.count() == 1);
    uint8_t full[32] = {};
    for (size_t i = 1; i < ezadmin::kMaxAdmins; i++) {
        full[0] = (uint8_t)(50 + i);
        CHECK(l.add(full, ezadmin::kRoleAdmin));
    }
    full[0] = 60;
    CHECK(!l.add(full, ezadmin::kRoleAdmin));
}

// Several owners: the last owner can't be removed or demoted, and the
// primary (first owner in list order) can be chosen.
static void testAdminListOwners() {
    ezadmin::AdminList l;
    uint8_t a[32] = {1}, b[32] = {2}, c[32] = {3}, x[32] = {9};
    CHECK(l.add(a, ezadmin::kRoleOwner));
    CHECK(l.add(b, ezadmin::kRoleAdmin));
    CHECK(l.add(c, ezadmin::kRoleOwner));
    CHECK(l.ownerCount() == 2 && l.owner()->pub[0] == 1);
    CHECK(!l.setRole(x, ezadmin::kRoleOwner));  // unknown id
    CHECK(!l.setRole(b, 7));                    // bad role
    CHECK(l.setRole(b, ezadmin::kRoleOwner) && l.ownerCount() == 3);
    CHECK(!l.makePrimary(x));
    CHECK(l.makePrimary(c) && l.owner()->pub[0] == 3 && l.at(0).pub[0] == 3);
    CHECK(l.at(1).pub[0] == 1 && l.at(2).pub[0] == 2);  // others keep their order
    CHECK(l.setRole(a, ezadmin::kRoleAdmin) && l.setRole(b, ezadmin::kRoleAdmin));
    CHECK(!l.makePrimary(a));  // not an owner
    CHECK(l.ownerCount() == 1);
    CHECK(!l.setRole(c, ezadmin::kRoleAdmin));  // last owner can't be demoted
    CHECK(!l.removeById(c));                    // nor removed
    CHECK(l.setRole(c, ezadmin::kRoleOwner));   // same role is a no-op
    CHECK(l.setRole(a, ezadmin::kRoleOwner));
    CHECK(l.removeById(c) && l.count() == 2 && l.owner()->pub[0] == 1);
    CHECK(l.ownerCount() == 1 && !l.removeById(a));
}

// A blob written by firmware with the 4-entry cap still loads, and a
// list larger than 4 round-trips.
static void testAdminBlobCompat() {
    uint8_t old[1 + 2 * ezadmin::kAdminRecLen] = {};
    old[0] = 2;
    old[1] = 0xAA;
    old[1 + 32] = ezadmin::kRoleOwner;
    old[1 + 33] = 5;  // counter 5, little-endian
    old[1 + ezadmin::kAdminRecLen] = 0xBB;
    old[1 + ezadmin::kAdminRecLen + 32] = ezadmin::kRoleAdmin;
    ezadmin::AdminList l;
    CHECK(l.deserialize(old, sizeof(old)) && l.count() == 2);
    CHECK(l.owner()->pub[0] == 0xAA && l.owner()->counter == 5 && l.ownerCount() == 1);

    uint8_t k[32] = {};
    for (int i = 0; i < 4; i++) {
        k[0] = (uint8_t)(0x10 + i);
        CHECK(l.add(k, i % 2 ? ezadmin::kRoleOwner : ezadmin::kRoleAdmin));
    }
    CHECK(l.count() == 6);
    uint8_t blob[ezadmin::kAdminBlobLen];
    size_t n = l.serialize(blob);
    CHECK(n == 1 + 6 * ezadmin::kAdminRecLen);
    ezadmin::AdminList m;
    CHECK(m.deserialize(blob, n) && m.count() == 6 && m.ownerCount() == 3);
    blob[0] = (uint8_t)(ezadmin::kMaxAdmins + 1);
    CHECK(!m.deserialize(blob, sizeof(blob)));
}

class MemBackend : public ezmbox::Backend {
public:
    std::vector<uint8_t> data;
    bool read(size_t off, uint8_t* buf, size_t n) override {
        if (off + n > data.size()) return false;
        memcpy(buf, data.data() + off, n);
        return true;
    }
    bool write(size_t off, const uint8_t* buf, size_t n) override {
        if (off + n > data.size()) data.resize(off + n);
        memcpy(data.data() + off, buf, n);
        return true;
    }
};

static void testMailboxStore() {
    MemBackend mem;
    ezmbox::Store s(mem, 3);
    CHECK(s.load() && s.count() == 0);
    uint8_t raw[10] = {1, 2, 3};
    CHECK(s.put(100, 1000, raw, 3));
    CHECK(!s.put(100, 1000, raw, 3));  // duplicate id
    CHECK(!s.put(101, 1000, raw, 0));
    CHECK(s.put(101, 2000, raw, 3));
    CHECK(s.put(102, 0, raw, 3));
    CHECK(s.count() == 3);
    // Full: the oldest (100) is overwritten.
    CHECK(s.put(103, 3000, raw, 3));
    CHECK(s.count() == 3 && !s.has(100) && s.has(103));
    uint8_t out[16];
    uint32_t at = 0;
    CHECK(s.read(101, out, sizeof(out), &at) == 3 && at == 2000 && out[2] == 3);
    CHECK(s.remove(101) && !s.remove(101));

    // Reload from the same bytes keeps entries and order.
    ezmbox::Store t(mem, 3);
    CHECK(t.load() && t.count() == 2);
    auto l = t.list();
    CHECK(l.size() == 2 && l[0].id == 102 && l[1].id == 103);
    CHECK(t.put(104, 3500, raw, 3));
    CHECK(t.list().back().id == 104);

    // Expiry: of 103 (3000) and 104 (3500), stored more than 100 s before 3550 older than 100 s at 3550 only 103 is;
    // 102 has no timestamp and stays.
    CHECK(t.expire(0, 100) == 0);
    CHECK(t.expire(3550, 100) == 1 && t.has(104) && t.has(102));
    t.clear();
    CHECK(t.count() == 0);
    ezmbox::Store u(mem, 3);
    CHECK(u.load() && u.count() == 0);
}

// Per-sender quota: one group flooding the store recycles its own slots
// and leaves the other groups' entries alone, also across a reload.
static void testMailboxQuota() {
    MemBackend mem;
    ezmbox::Store s(mem, 8);
    s.setGroupQuota(3);
    CHECK(s.load());
    uint8_t raw[4] = {9, 9, 9, 9};
    CHECK(s.put(1, 10, raw, 4, 7));  // real mail from group 7
    CHECK(s.put(2, 10, raw, 4, 8));  // real mail from group 8
    for (uint32_t id = 100; id < 140; id++) CHECK(s.put(id, 10, raw, 4, 0x42));
    CHECK(s.has(1) && s.has(2));
    size_t junk = 0;
    for (const auto& e : s.list()) junk += e.group == 0x42;
    CHECK(junk == 3 && s.count() == 5);
    ezmbox::Store t(mem, 8);
    t.setGroupQuota(3);
    CHECK(t.load() && t.count() == 5);
    CHECK(t.put(200, 10, raw, 4, 0x42) && t.has(1) && t.has(2) && t.count() == 5);
}

static void testFilter() {
    uint8_t bits[32] = {};
    bits[0xAB >> 3] |= 1 << (0xAB & 7);
    uint8_t p[8] = {0x11, 0xAB, 0, 0, 0, 0, 0, 0};
    CHECK(ezmbox::wantsPacket(0x11, bits, 0x02, p, sizeof(p)));
    CHECK(!ezmbox::wantsPacket(0x12, bits, 0x02, p, sizeof(p)));
    CHECK(!ezmbox::wantsPacket(0x11, bits, 0x01, p, sizeof(p)));
    p[1] = 0xAC;
    CHECK(!ezmbox::wantsPacket(0x11, bits, 0x02, p, sizeof(p)));
    CHECK(!ezmbox::wantsPacket(0x11, bits, 0x02, p, 3));
    uint32_t id = ezmbox::entryId(sha256, p, sizeof(p));
    uint8_t h[32];
    SHA256(p, sizeof(p), h);
    CHECK(id == ((uint32_t)h[0] | ((uint32_t)h[1] << 8) | ((uint32_t)h[2] << 16) | ((uint32_t)h[3] << 24)));
}

int main() {
    testRequestRoundTrip();
    testPairAndResponse();
    testAdminList();
    testAdminListOwners();
    testAdminBlobCompat();
    testMailboxStore();
    testMailboxQuota();
    testFilter();
    if (g_failures) {
        fprintf(stderr, "%d failure(s)\n", g_failures);
        return 1;
    }
    printf("home_admin: all tests passed\n");
    return 0;
}
