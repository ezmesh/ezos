// Host test for src/mesh/node_table.h: how ADVERTs update the node table.
#include <cstdio>
#include "mesh/node_table.h"

static int failures = 0;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d: CHECK(%s)\n", __FILE__, __LINE__, #c); failures++; } } while (0)

using namespace nodetable;

static void key(uint8_t k[32], uint8_t first, uint8_t id) {
    memset(k, 0, 32);
    k[0] = first;
    k[1] = id;
    k[2] = 0x5A;
}

static Advert adv(const uint8_t* k, const char* name, uint32_t ts, bool sig, uint32_t now) {
    Advert a;
    a.publicKey = k; a.name = name; a.timestamp = ts; a.sigValid = sig; a.nowMs = now;
    a.role = ROLE_CLIENT;
    return a;
}

int main() {
    std::vector<NodeInfo> t;
    uint8_t alice[32], mallory[32], bob[32];
    key(alice, 0x42, 1);
    key(mallory, 0x42, 2);   // same path hash as alice
    key(bob, 0x10, 3);

    CHECK(apply(t, adv(alice, "Alice", 1000, true, 1), 4).result == Result::Added);
    // Colliding path hash is a separate node, alice is untouched.
    CHECK(apply(t, adv(mallory, "Mallory", 5000, true, 2), 4).result == Result::Added);
    CHECK(t.size() == 2);
    CHECK(strcmp(findByKey(t, alice)->name, "Alice") == 0);

    // Replayed or older signed ADVERT: ignored.
    CHECK(apply(t, adv(alice, "OldName", 1000, true, 3), 4).result == Result::Ignored);
    CHECK(apply(t, adv(alice, "OldName", 900, true, 3), 4).result == Result::Ignored);
    CHECK(strcmp(findByKey(t, alice)->name, "Alice") == 0);
    CHECK(findByKey(t, alice)->advertTimestamp == 1000);
    // Newer signed ADVERT: accepted.
    Outcome o = apply(t, adv(alice, "Alice2", 1001, true, 4), 4);
    CHECK(o.result == Result::Updated && o.identityChanged);
    CHECK(strcmp(findByKey(t, alice)->name, "Alice2") == 0);

    // Unsigned ADVERT never changes a signed entry.
    CHECK(apply(t, adv(alice, "Forged", 99999, false, 5), 4).result == Result::Ignored);
    CHECK(strcmp(findByKey(t, alice)->name, "Alice2") == 0);

    // Fill the table, then unsigned spam may only displace unsigned.
    CHECK(apply(t, adv(bob, "Bob", 10, true, 6), 4).result == Result::Added);
    uint8_t junk[32];
    key(junk, 0x77, 50);
    CHECK(apply(t, adv(junk, "junk0", 1, false, 7), 4).result == Result::Added);  // 4/4
    for (uint8_t i = 51; i < 80; i++) {
        key(junk, 0x77, i);
        apply(t, adv(junk, "junk", 1, false, 100 + i), 4);
    }
    CHECK(t.size() == 4);
    CHECK(findByKey(t, alice) && findByKey(t, mallory) && findByKey(t, bob));
    int unsignedCount = 0;
    for (auto& n : t) unsignedCount += !n.sigValid;
    CHECK(unsignedCount == 1);

    // Unsigned into a full table of signed entries: refused.
    std::vector<NodeInfo> s;
    uint8_t k1[32], k2[32], k3[32];
    key(k1, 1, 1); key(k2, 2, 2); key(k3, 3, 3);
    apply(s, adv(k1, "a", 5, true, 1), 2);
    apply(s, adv(k2, "b", 5, true, 2), 2);
    CHECK(apply(s, adv(k3, "c", 5, false, 3), 2).result == Result::Ignored);
    // A signed newcomer displaces the least recently heard signed entry.
    CHECK(apply(s, adv(k3, "c", 5, true, 3), 2).result == Result::Added);
    CHECK(!findByKey(s, k1) && findByKey(s, k2) && findByKey(s, k3));

    // Unsigned entries can be refreshed by unsigned ADVERTs and upgraded
    // by a signed one.
    std::vector<NodeInfo> u;
    apply(u, adv(k1, "u1", 5, false, 1), 4);
    CHECK(apply(u, adv(k1, "u2", 3, false, 2), 4).result == Result::Updated);
    CHECK(apply(u, adv(k1, "signed", 1, true, 3), 4).result == Result::Updated);
    CHECK(u[0].sigValid && strcmp(u[0].name, "signed") == 0);

    // A newer signed ADVERT without a position clears the stored one; an
    // unsigned one for a signed node changes nothing.
    std::vector<NodeInfo> g;
    uint8_t kg[32];
    key(kg, 0x77, 9);
    Advert withLoc = adv(kg, "geo", 10, true, 1);
    withLoc.hasLocation = true; withLoc.latitude = 1.5f; withLoc.longitude = 2.5f;
    CHECK(apply(g, withLoc, 4).result == Result::Added && g[0].hasLocation);
    CHECK(apply(g, adv(kg, "geo", 11, false, 2), 4).result == Result::Ignored && g[0].hasLocation);
    Outcome cl = apply(g, adv(kg, "geo", 12, true, 3), 4);
    CHECK(cl.result == Result::Updated && cl.changed && !g[0].hasLocation);
    CHECK(g[0].latitude == 0 && g[0].longitude == 0);

    if (failures) { fprintf(stderr, "node_table: %d failure(s)\n", failures); return 1; }
    printf("node_table: ok\n");
    return 0;
}
