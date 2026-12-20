// Host test for src/mesh/region_scope.h (MeshCore region scopes).
// Expected values were computed independently from upstream's algorithm
// (TransportKeyStore::getAutoKeyFor + TransportKey::calcTransportCode):
//   key  = SHA-256("#" + name)[0..16]
//   code = HMAC-SHA256(key, type || payload)[0..2], little-endian
#include <openssl/hmac.h>
#include <openssl/sha.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "mesh/region_scope.h"

static int g_fail = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)

static bool sha(const uint8_t* d, size_t n, uint8_t out[32]) {
    SHA256(d, n, out);
    return true;
}
static bool mac(const uint8_t* k, size_t kl, const uint8_t* d, size_t n, uint8_t out[32]) {
    unsigned int len = 32;
    return HMAC(EVP_sha256(), k, (int)kl, d, n, out, &len) != nullptr;
}

static void hex(const uint8_t* b, size_t n, char* out) {
    for (size_t i = 0; i < n; i++) sprintf(out + 2 * i, "%02x", b[i]);
}

int main() {
    uint8_t payload[20];
    for (int i = 0; i < 20; i++) payload[i] = (uint8_t)(i + 1);

    scope::Key k;
    char h[33];
    CHECK(scope::deriveKey(sha, "nl", k));
    hex(k.bytes, 16, h);
    CHECK(strcmp(h, "a8289f73665c28057d4f3815a6002921") == 0);
    CHECK(scope::transportCode(mac, k, 5, payload, 20) == 0x2c06);

    scope::Key k2;
    CHECK(scope::deriveKey(sha, "#nl", k2));  // leading '#' is not doubled
    CHECK(memcmp(k.bytes, k2.bytes, 16) == 0);

    scope::Key zh;
    CHECK(scope::deriveKey(sha, "nl-zh", zh));
    hex(zh.bytes, 16, h);
    CHECK(strcmp(h, "077329ebecab6c87ab3a1d5bb58ac29e") == 0);
    CHECK(scope::transportCode(mac, zh, 5, payload, 20) == 0x5283);

    CHECK(!scope::validName(""));
    CHECK(!scope::validName("#"));
    CHECK(!scope::validName("nl zh"));
    CHECK(!scope::validName("$secret"));
    CHECK(!scope::validName("abcdefghijabcdefghijabcdefghij"));  // 30 > 29
    CHECK(scope::validName("abcdefghijabcdefghijabcdefghi"));

    // Repeater table: defaults allow unscoped floods, drop unknown scopes.
    scope::RegionTable<4> t;
    uint16_t nl = scope::transportCode(mac, k, 5, payload, 20);
    uint16_t zhc = scope::transportCode(mac, zh, 5, payload, 20);
    CHECK(t.floodAllowed(mac, 0x01, 0, 5, payload, 20));
    CHECK(t.floodAllowed(mac, 0x00, 0, 5, payload, 20));  // code 0 = unscoped
    CHECK(!t.floodAllowed(mac, 0x00, nl, 5, payload, 20));
    CHECK(t.put(sha, "nl"));
    CHECK(t.floodAllowed(mac, 0x00, nl, 5, payload, 20));
    CHECK(!t.floodAllowed(mac, 0x00, zhc, 5, payload, 20));  // child is its own region
    CHECK(t.setFlood("nl", false));
    CHECK(!t.floodAllowed(mac, 0x00, nl, 5, payload, 20));
    t.setWildcardFlood(false);
    CHECK(!t.floodAllowed(mac, 0x01, 0, 5, payload, 20));
    CHECK(!t.floodAllowed(mac, 0x02, 0, 5, payload, 20));  // DIRECT is never a flood
    CHECK(t.put(sha, "#nl-zh"));
    CHECK(t.find("nl-zh") == 1);
    CHECK(t.remove("nl"));
    CHECK(t.count() == 1 && t.find("nl-zh") == 0);
    CHECK(!t.put(sha, "bad name"));

    if (g_fail) {
        printf("%d failure(s)\n", g_fail);
        return 1;
    }
    printf("region_scope: all tests passed\n");
    return 0;
}
