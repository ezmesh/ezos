// Host test for src/home/scope_tag.h: tagging logged packets with their
// region scope, the watch list, and the route / tcode / scope JSON.
#include <openssl/hmac.h>
#include <openssl/sha.h>

#include <cstdio>
#include <cstring>
#include <string>

#include "home/lan_api_proto.h"
#include "home/scope_tag.h"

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

int main() {
    uint8_t payload[20];
    for (int i = 0; i < 20; i++) payload[i] = (uint8_t)(i + 1);
    char tag[scopetag::kTagLen];

    scope::RegionTable<4> own;
    CHECK(own.put(sha, "nl", true));
    CHECK(own.put(sha, "nl-zh", false));  // denied for forwarding, still recognised
    scope::RegionTable<16> watch;

    // Codes from tools/tests/region_scope (same payload, type 5).
    const uint16_t nl = 0x2c06, zh = 0x5283;
    using scopetag::Kind;
    CHECK(scopetag::classify(mac, own, watch, 0, nl, 5, payload, 20, tag) == Kind::kKnown);
    CHECK(strcmp(tag, "nl") == 0);
    CHECK(scopetag::classify(mac, own, watch, 0, zh, 5, payload, 20, tag) == Kind::kKnown);
    CHECK(strcmp(tag, "nl-zh") == 0);
    CHECK(scopetag::classify(mac, own, watch, 3, nl, 5, payload, 20, tag) == Kind::kKnown);
    CHECK(scopetag::classify(mac, own, watch, 1, nl, 5, payload, 20, tag) == Kind::kNone);
    CHECK(strcmp(tag, "none") == 0);
    CHECK(scopetag::classify(mac, own, watch, 2, 0, 5, payload, 20, tag) == Kind::kNone);
    CHECK(scopetag::classify(mac, own, watch, 0, 0, 5, payload, 20, tag) == Kind::kNone);
    // Code for a different payload type does not match.
    CHECK(scopetag::classify(mac, own, watch, 0, nl, 4, payload, 20, tag) == Kind::kUnknown);
    CHECK(strcmp(tag, "unknown") == 0);

    // A watched region is recognised; forwarding is not touched.
    scope::Key be;
    CHECK(scope::deriveKey(sha, "be", be));
    uint16_t beCode = scope::transportCode(mac, be, 5, payload, 20);
    CHECK(scopetag::classify(mac, own, watch, 0, beCode, 5, payload, 20, tag) == Kind::kUnknown);
    CHECK(scopetag::loadWatch(sha, watch, "be,de,,bad name,#uk") == 3);
    CHECK(watch.find("uk") >= 0 && watch.find("de") >= 0);
    CHECK(scopetag::classify(mac, own, watch, 0, beCode, 5, payload, 20, tag) == Kind::kKnown);
    CHECK(strcmp(tag, "be") == 0);
    CHECK(own.count() == 2);
    CHECK(!own.floodAllowed(mac, 0, beCode, 5, payload, 20));
    CHECK(scopetag::loadWatch(sha, watch, "") == 0);

    CHECK(strcmp(scopetag::routeName(0), "transport_flood") == 0);
    CHECK(strcmp(scopetag::routeName(1), "flood") == 0);
    CHECK(strcmp(scopetag::routeName(2), "direct") == 0);
    CHECK(strcmp(scopetag::routeName(3), "transport_direct") == 0);

    // JSON: unset route leaves the fields out; set route adds them.
    lanapi::Event e;
    e.type = lanapi::EventType::kChannel;
    std::string o;
    lanapi::encodeEvent(e, "n", o);
    CHECK(o.find("\"route\"") == std::string::npos);
    e.route = 0;
    e.tcode = nl;
    snprintf(e.scope, sizeof(e.scope), "nl");
    o.clear();
    lanapi::encodeEvent(e, "n", o);
    CHECK(o.find(",\"route\":\"transport_flood\",\"tcode\":11270,\"scope\":\"nl\"") != std::string::npos);

    lanapi::Event s;
    s.type = lanapi::EventType::kStats;
    s.stats = lanapi::StatsObs{};
    s.floods[0] = 7;
    s.floods[1] = 2;
    s.floods[2] = 1;
    o.clear();
    lanapi::encodeEvent(s, "n", o);
    CHECK(o.find("\"fl_none\":7,\"fl_known\":2,\"fl_unknown\":1") != std::string::npos);

    if (g_fail) {
        printf("%d failure(s)\n", g_fail);
        return 1;
    }
    printf("scope_tag: ok\n");
    return 0;
}
