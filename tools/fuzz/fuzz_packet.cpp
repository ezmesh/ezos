#include "mesh/packet.h"
#include "mesh/routing.h"
#include <cassert>
#include <cstring>
static void roundtrip(const MeshPacket& p) {
    uint8_t bytes[MeshPacket::MAX_SIZE];
    size_t n = p.serialize(bytes, sizeof(bytes));
    assert(n);
    MeshPacket q{};
    assert(q.deserialize(bytes, n) == n);
    assert(q.pathLen == p.pathLen && q.pathHashSize == p.pathHashSize);
    assert(q.payloadLen == p.payloadLen);
    assert(!memcmp(q.path, p.path, p.pathLen));
    assert(!memcmp(q.payload, p.payload, p.payloadLen));
}
extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    MeshPacket p{};
    if (!p.deserialize(data, size)) return 0;
    assert(p.isValid());
    roundtrip(p);
    uint8_t key[32]{};
    if (size >= sizeof(key)) memcpy(key, data, sizeof(key));
    Router router;
    router.shouldRebroadcast(p, key);
    p.isInPath(key);
    if (p.addToPath(key)) roundtrip(p);
    return 0;
}
