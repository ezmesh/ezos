// Host test for reqsender::candidates (src/home/req_sender.h): admin keys
// must be tried for a REQ even when the sender was never heard (#649).
#include <stdio.h>
#include <stdlib.h>

#include "home/req_sender.h"

static int fails = 0;
#define CHECK(c)                                              \
    do {                                                      \
        if (!(c)) {                                           \
            fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, #c); \
            fails++;                                          \
        }                                                     \
    } while (0)

static void key(uint8_t* k, uint8_t first, uint8_t fill) {
    memset(k, fill, 32);
    k[0] = first;
}

int main() {
    uint8_t a[32], b[32], c[32], adm[32], admOther[32];
    key(a, 0x6c, 1);
    key(b, 0x6c, 2);
    key(c, 0x11, 3);
    key(adm, 0x6c, 9);
    key(admOther, 0xf7, 9);
    const uint8_t* out[8];

    // Unknown sender: only the admin key with the matching byte is tried.
    const uint8_t* admins[] = {admOther, adm};
    size_t n = reqsender::candidates(0x6c, nullptr, 0, admins, 2, out, 8);
    CHECK(n == 1 && out[0] == adm);

    // Heard nodes come first; an admin already heard is not listed twice.
    uint8_t admCopy[32];
    memcpy(admCopy, adm, 32);
    const uint8_t* nodes[] = {a, c, admCopy, b};
    n = reqsender::candidates(0x6c, nodes, 4, admins, 2, out, 8);
    CHECK(n == 3 && out[0] == a && out[1] == admCopy && out[2] == b);

    // No match anywhere.
    CHECK(reqsender::candidates(0x22, nodes, 4, admins, 2, out, 8) == 0);

    // Capacity is respected.
    n = reqsender::candidates(0x6c, nodes, 4, admins, 2, out, 1);
    CHECK(n == 1 && out[0] == a);

    if (fails) return 1;
    printf("req_sender: ok\n");
    return 0;
}
