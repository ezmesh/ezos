// Host test for the home node's signal-test responder (src/home/sigt_proto.h):
// flood pings only from admin keys at 1 per 10 s, reply body with path.
#include <stdio.h>
#include <string.h>

#include "home/sigt_proto.h"

static int fails = 0;
#define CHECK(c)                                                         \
    do {                                                                 \
        if (!(c)) {                                                      \
            fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, #c);  \
            fails++;                                                     \
        }                                                                \
    } while (0)

int main() {
    // Nonce: alphanumeric prefix only, capped.
    char n[sigt::kMaxNonce + 1];
    CHECK(sigt::nonce("ab12;x", 6, n) == 4 && strcmp(n, "ab12") == 0);
    CHECK(sigt::nonce(";x", 2, n) == 0);
    CHECK(sigt::nonce("0123456789abcdefXYZ", 19, n) == 16);

    // Flood: admin only.
    sigt::PeerRate r;
    CHECK(!sigt::allowed(r, false, true, true, 1000));   // contact, flood: no
    CHECK(sigt::allowed(r, true, false, true, 1000));    // admin, flood: yes
    CHECK(!sigt::allowed(r, true, false, true, 10999));  // within 10 s
    CHECK(sigt::allowed(r, true, false, true, 11000));   // 10 s later
    // Direct has its own 3 s budget, untouched by flood replies.
    CHECK(sigt::allowed(r, true, false, false, 11001));
    CHECK(!sigt::allowed(r, true, false, false, 13000));
    CHECK(sigt::allowed(r, true, false, false, 14001));
    // Direct: contacts too, strangers never.
    sigt::PeerRate c;
    CHECK(sigt::allowed(c, false, true, false, 5));
    sigt::PeerRate s;
    CHECK(!sigt::allowed(s, false, false, false, 5));
    // A reply at millis() == 0 still arms the limiter.
    sigt::PeerRate z;
    CHECK(sigt::allowed(z, true, false, true, 0));
    CHECK(!sigt::allowed(z, true, false, true, 5000));

    char out[171];
    const uint8_t path[] = {0xA1, 0x3F, 0x07};
    size_t len = sigt::replyBody("abc", -97, -55, 3, path, 3, 1, true, out, sizeof(out));
    CHECK(len == strlen(out) && strcmp(out, "Rabc;-97;-55;3;A1.3F.07") == 0);
    len = sigt::replyBody("abc", -97, -55, 0, nullptr, 0, 1, true, out, sizeof(out));
    CHECK(strcmp(out, "Rabc;-97;-55;0;") == 0 && len == 15);
    len = sigt::replyBody("abc", -40, 80, 3, path, 3, 1, false, out, sizeof(out));
    CHECK(strcmp(out, "Rabc;-40;80;3") == 0 && len == 13);
    // 2-byte hashes.
    const uint8_t path2[] = {0xA1, 0xB2, 0x3F, 0x00};
    sigt::replyBody("n", 1, 2, 2, path2, 4, 2, true, out, sizeof(out));
    CHECK(strcmp(out, "Rn;1;2;2;A1B2.3F00") == 0);
    // Truncation keeps whole hops and stays NUL-terminated within cap.
    char small[22];
    len = sigt::replyBody("abc", -97, -55, 3, path, 3, 1, true, small, sizeof(small));
    CHECK(len < sizeof(small) && strlen(small) == len && strcmp(small, "Rabc;-97;-55;3;A1.3F") == 0);
    // Long path: 64 one-byte hops never overflow.
    uint8_t lp[64];
    memset(lp, 0xEE, sizeof(lp));
    len = sigt::replyBody("0123456789abcdef", -120, -200, 63, lp, 64, 1, true, out, sizeof(out));
    CHECK(len < sizeof(out) && strlen(out) == len && out[len - 1] == 'E');
    // Base does not fit: 0.
    char tiny[4];
    CHECK(sigt::replyBody("abc", -97, -55, 3, path, 3, 1, true, tiny, sizeof(tiny)) == 0);

    if (fails) return 1;
    printf("sigt_proto: ok\n");
    return 0;
}
