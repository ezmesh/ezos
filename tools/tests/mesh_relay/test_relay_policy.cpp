// Host tests for src/mesh/relay_policy.h. Expected values follow upstream
// MeshCore (see the references at the top of relay_policy.h).
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "mesh/relay_policy.h"

static int g_fail = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)

static uint8_t kSelf[32] = {0xAB, 0xCD, 0xEF, 0x01};

static MeshPacket mk(uint8_t route, uint8_t type, uint8_t hs, uint8_t hops) {
    MeshPacket p;
    memset(&p, 0, sizeof(p));
    p.setRouteType(route);
    p.setPayloadType(type);
    p.pathHashSize = hs;
    p.pathLen = hs * hops;
    for (size_t i = 0; i < p.pathLen; i++) p.path[i] = (uint8_t)(0x10 + i);
    p.payloadLen = 20;
    for (int i = 0; i < 20; i++) p.payload[i] = (uint8_t)i;
    return p;
}

static void testDelay() {
    // 5 * (airtime * factor), truncated like upstream's uint32 cast.
    CHECK(relay::retransmitDelayBound(400, 0.5f) == 1000);
    CHECK(relay::retransmitDelayBound(400, 0.3f) == 600);
    CHECK(relay::retransmitDelayBound(401, 0.5f) == 1000);
    CHECK(relay::retransmitDelayBound(400, 0.0f) == 0);
    MeshPacket p = mk(RouteType::FLOOD, PayloadType::TXT_MSG, 2, 3);
    CHECK(relay::delayAirtimeBytes(p) == 6 + 20 + 2);
}

static void testHopLimits() {
    relay::Policy pol;
    CHECK(!relay::floodHopLimitExceeded(mk(RouteType::FLOOD, PayloadType::TXT_MSG, 1, 63), pol));
    CHECK(relay::floodHopLimitExceeded(mk(RouteType::FLOOD, PayloadType::ADVERT, 1, 8), pol));
    CHECK(!relay::floodHopLimitExceeded(mk(RouteType::FLOOD, PayloadType::ADVERT, 1, 7), pol));
    pol.floodMaxUnscoped = 3;
    CHECK(relay::floodHopLimitExceeded(mk(RouteType::FLOOD, PayloadType::TXT_MSG, 1, 3), pol));
    MeshPacket t = mk(RouteType::TRANSPORT_FLOOD, PayloadType::TXT_MSG, 1, 3);
    CHECK(relay::floodHopLimitExceeded(t, pol));  // code 0 = unscoped
    t.transportCodes[0] = 0x1234;
    CHECK(!relay::floodHopLimitExceeded(t, pol));
    pol.floodMax = 3;
    CHECK(relay::floodHopLimitExceeded(t, pol));
}

static void testLoop() {
    MeshPacket p = mk(RouteType::FLOOD, PayloadType::TXT_MSG, 1, 4);
    for (int i = 0; i < 3; i++) p.path[i] = kSelf[0];
    CHECK(!relay::isLooped(p, kSelf, relay::LoopDetect::Minimal));  // 1-byte: 4 needed
    p.path[3] = kSelf[0];
    CHECK(relay::isLooped(p, kSelf, relay::LoopDetect::Minimal));
    CHECK(!relay::isLooped(p, kSelf, relay::LoopDetect::Off));
    MeshPacket q = mk(RouteType::FLOOD, PayloadType::TXT_MSG, 2, 3);
    memcpy(q.path, kSelf, 2);
    CHECK(!relay::isLooped(q, kSelf, relay::LoopDetect::Minimal));
    CHECK(relay::isLooped(q, kSelf, relay::LoopDetect::Strict));
    memcpy(q.path + 4, kSelf, 2);
    CHECK(relay::isLooped(q, kSelf, relay::LoopDetect::Minimal));
    relay::Policy pol;
    CHECK(!relay::floodForwardPolicyAllows(q, kSelf, pol));
    CHECK(!relay::floodForwardPolicyAllows(mk(RouteType::DIRECT, PayloadType::TXT_MSG, 1, 1), kSelf, pol));
}

static MeshPacket mkTrace(uint8_t pathSz, const uint8_t* route, size_t routeLen, uint8_t snrs) {
    MeshPacket p = mk(RouteType::DIRECT, PayloadType::TRACE, 1, snrs);
    memset(p.payload, 0, 9);
    p.payload[8] = pathSz;
    memcpy(p.payload + 9, route, routeLen);
    p.payloadLen = (uint16_t)(9 + routeLen);
    return p;
}

static void testTrace() {
    uint8_t route1[3] = {0x11, kSelf[0], 0x22};
    CHECK(relay::traceStep(mkTrace(0, route1, 3, 0), kSelf) == relay::TraceStep::Drop);
    CHECK(relay::traceStep(mkTrace(0, route1, 3, 1), kSelf) == relay::TraceStep::Forward);
    CHECK(relay::traceStep(mkTrace(0, route1, 3, 3), kSelf) == relay::TraceStep::EndOfPath);
    uint8_t route2[4] = {0x11, 0x11, kSelf[0], kSelf[1]};  // 2-byte hashes
    CHECK(relay::traceStep(mkTrace(1, route2, 4, 1), kSelf) == relay::TraceStep::Forward);
    CHECK(relay::traceStep(mkTrace(1, route2, 4, 0), kSelf) == relay::TraceStep::Drop);
    MeshPacket f = mkTrace(0, route1, 3, 1);
    CHECK(relay::traceAppendSnr(f, -7.25f));
    CHECK(f.pathLen == 2 && (int8_t)f.path[1] == -29);
    // Seen key includes the hop count for TRACE so the return leg differs.
    uint8_t a[2 + MAX_PACKET_PAYLOAD], b[2 + MAX_PACKET_PAYLOAD];
    MeshPacket g = mkTrace(0, route1, 3, 1);
    size_t na = relay::seenKeyInput(g, a);
    size_t nb = relay::seenKeyInput(f, b);
    CHECK(na == nb && memcmp(a, b, na) != 0);
    MeshPacket t = mk(RouteType::FLOOD, PayloadType::TXT_MSG, 1, 1);
    MeshPacket t2 = mk(RouteType::FLOOD, PayloadType::TXT_MSG, 1, 5);
    na = relay::seenKeyInput(t, a);
    nb = relay::seenKeyInput(t2, b);
    CHECK(na == 21 && na == nb && memcmp(a, b, na) == 0);
    nb = relay::seenKeyInput(t2, b, true);
    CHECK(nb == 22);
}

static void testDirectAck() {
    MeshPacket p = mk(RouteType::DIRECT, PayloadType::TXT_MSG, 2, 2);
    CHECK(!relay::isNextHop(p, kSelf));
    memcpy(p.path, kSelf, 2);
    CHECK(relay::isNextHop(p, kSelf));
    relay::removeFirstHop(p);
    CHECK(p.pathLen == 2 && p.path[0] == 0x12);

    MeshPacket m = mk(RouteType::TRANSPORT_DIRECT, PayloadType::MULTIPART, 1, 1);
    m.payload[0] = (2 << 4) | PayloadType::ACK;
    m.payloadLen = 5;
    MeshPacket out;
    uint8_t rem = 0;
    CHECK(relay::unwrapMultipartAck(m, out, rem));
    CHECK(rem == 2 && out.getPayloadType() == PayloadType::ACK && out.getRouteType() == RouteType::DIRECT);
    CHECK(out.payloadLen == 4 && out.payload[0] == 1 && out.pathLen == 1);
    CHECK(relay::multipartAckExtraDelay(rem) == 900);
    m.payload[0] = (1 << 4) | PayloadType::TXT_MSG;
    CHECK(!relay::unwrapMultipartAck(m, out, rem));
    MeshPacket ack = mk(RouteType::TRANSPORT_DIRECT, PayloadType::ACK, 1, 1);
    ack.transportCodes[0] = 7;
    relay::normaliseDirectAck(ack);
    CHECK(ack.getRouteType() == RouteType::DIRECT && ack.transportCodes[0] == 0);
}

int main() {
    testDelay();
    testHopLimits();
    testLoop();
    testTrace();
    testDirectAck();
    if (g_fail) { printf("%d failure(s)\n", g_fail); return 1; }
    printf("mesh_relay: all tests passed\n");
    return 0;
}
