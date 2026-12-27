// Host test for the node side of the dual request transport: the REQ /
// RESPONSE trailers that carry multi-part replies (src/mesh/datagram.h)
// and the admin reply cache that answers a repeated request without
// running it twice (ezadmin::ReplyCache, src/home/admin_proto.h).
#include <stdio.h>
#include <string.h>

#include <vector>

#include "home/admin_proto.h"
#include "mesh/datagram.h"

static int fails = 0;
#define CHECK(c)                                                         \
    do {                                                                 \
        if (!(c)) {                                                      \
            fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, #c);  \
            fails++;                                                     \
        }                                                                \
    } while (0)

static void testReqExt() {
    uint8_t data[40];
    memset(data, 'x', sizeof(data));
    uint8_t buf[datagram::kMaxPlain] = {};
    datagram::EzReq rq;

    // No trailer: zero padding reads as "single reply only".
    size_t n = datagram::buildEzReq(7, datagram::kReqAdmin, data, 10, buf, sizeof(buf));
    size_t padded = (n + 15) / 16 * 16;
    CHECK(datagram::parseEzReq(buf, padded, rq));
    datagram::ReqExt e = datagram::parseReqExt(buf, padded, rq);
    CHECK(!e.multi && e.mask == 0);

    // Multi flag survives padding and an old parser still reads the data.
    memset(buf, 0, sizeof(buf));
    n = datagram::buildEzReqExt(7, datagram::kReqAdmin, data, 10, true, 0, buf, sizeof(buf));
    CHECK(n == 6 + 10 + 1);
    CHECK(datagram::parseEzReq(buf, 32, rq) && rq.len == 10);
    e = datagram::parseReqExt(buf, 32, rq);
    CHECK(e.multi && e.mask == 0);

    // Re-request of parts 1 and 3.
    memset(buf, 0, sizeof(buf));
    n = datagram::buildEzReqExt(8, datagram::kReqAdmin, data, 10, true, 0x000A, buf, sizeof(buf));
    CHECK(n == 6 + 10 + 3);
    CHECK(datagram::parseEzReq(buf, 32, rq));
    e = datagram::parseReqExt(buf, 32, rq);
    CHECK(e.multi && e.mask == 0x000A);

    // A full-size request has no room for a trailer.
    uint8_t big[datagram::kMaxReqData];
    memset(big, 'y', sizeof(big));
    CHECK(datagram::buildEzReqExt(9, datagram::kReqAdmin, big, sizeof(big), true, 0, buf,
                                  sizeof(buf)) == 0);
    CHECK(datagram::buildEzReqExt(9, datagram::kReqAdmin, big, sizeof(big), false, 0, buf,
                                  sizeof(buf)) == 6 + sizeof(big));
}

static void testParts() {
    CHECK(datagram::partCount(0) == 1);
    CHECK(datagram::partCount(datagram::kMaxPartData) == 1);
    CHECK(datagram::partCount(datagram::kMaxPartData + 1) == 2);
    CHECK(datagram::partCount(datagram::kMaxMultiReply) == datagram::kMaxParts);
    CHECK(datagram::partCount(datagram::kMaxMultiReply + 1) == 0);

    // 600 bytes split into 4 parts; reassemble out of order.
    std::vector<uint8_t> reply(600);
    for (size_t i = 0; i < reply.size(); i++) reply[i] = (uint8_t)(i * 7 + 1);
    size_t total = datagram::partCount(reply.size());
    CHECK(total == 4);
    std::vector<uint8_t> got(reply.size(), 0);
    size_t order[] = {3, 0, 2, 1};
    for (size_t k = 0; k < total; k++) {
        uint8_t plain[datagram::kMaxPlain] = {};
        size_t n = datagram::buildEzRespPart(42, reply.data(), reply.size(), order[k], plain,
                                             sizeof(plain));
        CHECK(n > 0 && n <= datagram::kMaxPlain);
        datagram::EzResp r;
        CHECK(datagram::parseEzResp(plain, (n + 15) / 16 * 16, r));
        CHECK(r.tag == 42);
        datagram::RespPart p = datagram::parseRespPart(plain, (n + 15) / 16 * 16, r);
        CHECK(p.present && p.idx == order[k] && p.total == total);
        memcpy(got.data() + p.idx * datagram::kMaxPartData, r.data, r.len);
    }
    CHECK(got == reply);

    // A plain single RESPONSE is not mistaken for a part.
    uint8_t plain[datagram::kMaxPlain] = {};
    size_t n = datagram::buildEzResp(1, reply.data(), 20, plain, sizeof(plain));
    datagram::EzResp r;
    CHECK(datagram::parseEzResp(plain, 32, r));
    CHECK(!datagram::parseRespPart(plain, 32, r).present);
    (void)n;

    // Bad trailers: idx past total, total 0, total too large.
    plain[25] = datagram::kRespExtPart;
    plain[26] = 2;
    plain[27] = 2;
    CHECK(!datagram::parseRespPart(plain, 32, r).present);
    plain[26] = 0;
    plain[27] = 0;
    CHECK(!datagram::parseRespPart(plain, 32, r).present);
    plain[27] = datagram::kMaxParts + 1;
    CHECK(!datagram::parseRespPart(plain, 32, r).present);
    CHECK(datagram::buildEzRespPart(1, reply.data(), reply.size(), 4, plain, sizeof(plain)) == 0);
}

static void testReplyCache() {
    static ezadmin::ReplyCache c;
    uint8_t idA[8], idB[8];
    memset(idA, 0xA, 8);
    memset(idB, 0xB, 8);
    uint8_t f1[] = {1, 2, 3}, f2[] = {4, 5}, f3[] = {6}, f4[] = {7, 7, 7, 7};
    size_t len = 0;
    CHECK(c.find(idA, 10, 0, len) == nullptr);
    c.put(idA, 10, f1, sizeof(f1), 1000);
    const uint8_t* got = c.find(idA, 10, 2000, len);
    CHECK(got && len == 3 && memcmp(got, f1, 3) == 0);
    // Another admin with the same counter, or another counter: miss.
    CHECK(c.find(idB, 10, 2000, len) == nullptr);
    CHECK(c.find(idA, 11, 2000, len) == nullptr);
    // Expires after kReplyCacheMs.
    CHECK(c.find(idA, 10, 1000 + ezadmin::kReplyCacheMs, len) == nullptr);
    // Works across millis() wrap.
    c.put(idB, 5, f2, sizeof(f2), 0xFFFFFF00u);
    CHECK(c.find(idB, 5, 0x100, len) && len == 2);
    // Putting the same key again replaces, not duplicates.
    c.put(idB, 5, f3, sizeof(f3), 0x200);
    CHECK(c.find(idB, 5, 0x300, len) && len == 1);
    // Oldest slot is evicted once full (3 slots).
    c.put(idA, 11, f4, sizeof(f4), 3000);
    c.put(idA, 12, f4, sizeof(f4), 3000);
    CHECK(c.find(idA, 10, 3000, len) == nullptr);
    CHECK(c.find(idA, 12, 3000, len) != nullptr);
    // Oversized frames are not stored.
    static uint8_t huge[ezadmin::kMaxFrame + 1];
    c.put(idA, 99, huge, sizeof(huge), 3000);
    CHECK(c.find(idA, 99, 3000, len) == nullptr);
    c.clear();
    CHECK(c.find(idA, 12, 3000, len) == nullptr);
}

int main() {
    testReqExt();
    testParts();
    testReplyCache();
    if (fails) {
        fprintf(stderr, "%d failure(s)\n", fails);
        return 1;
    }
    printf("dual_req node side ok\n");
    return 0;
}
