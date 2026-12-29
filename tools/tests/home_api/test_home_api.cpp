// Host test for src/home/lan_api_proto.h (issue #576).
#include <cstdio>
#include <cstring>
#include <string>

#include "home/lan_api_proto.h"

using namespace lanapi;

static int failures = 0;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d CHECK failed: %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)

static std::string san(const char* s, size_t n, size_t cap = 64) {
    char out[256];
    sanitizeUtf8((const uint8_t*)s, n, out, cap);
    return out;
}

static void testUtf8() {
    CHECK(san("hello", 5) == "hello");
    CHECK(san("caf\xc3\xa9", 5) == "caf\xc3\xa9");
    CHECK(san("a\xff" "b", 3) == "a?b");
    CHECK(san("\xc0\xaf", 2) == "??");                 // overlong '/'
    CHECK(san("\xed\xa0\x80", 3) == "???");            // surrogate
    CHECK(san("x\xe2\x82", 3) == "x??");               // truncated sequence
    CHECK(san("a\nb\x01", 4) == "a b?");
    CHECK(san("\xf0\x9f\x98\x80", 4) == "\xf0\x9f\x98\x80");
    // A sequence that doesn't fit is dropped whole.
    CHECK(san("ab\xc3\xa9", 4, 4) == "ab");
    const char* t = "ab\xc3\xa9";
    CHECK(utf8Prefix(t, 4, 3) == 2);
    CHECK(utf8Prefix(t, 4, 4) == 4);
    std::string j;
    jsonString(j, "a\"b\\c\n\x01");
    CHECK(j == "\"a\\\"b\\\\c\\n\\u0001\"");
}

static Event ev(const char* text) {
    Event e;
    e.type = EventType::kChannel;
    strcpy(e.channel, "#test");
    strcpy(e.from, "bob");
    strcpy(e.text, text);
    e.ts = 1700000000;
    e.rssi = -80;
    e.snr = 5.25f;
    e.hops = 2;
    e.id = 0xa1b2c3d4;
    return e;
}

static void testEvents() {
    std::string o;
    encodeEvent(ev("hi"), "home-a", o);
    CHECK(o == "{\"type\":\"chan\",\"channel\":\"#test\",\"from\":\"bob\",\"text\":\"hi\","
               "\"ts\":1700000000,\"rssi\":-80,\"snr\":5.25,\"hops\":2,\"id\":\"a1b2c3d4\",\"node\":\"home-a\"}");
    Event d = ev("x");
    d.type = EventType::kDm;
    strcpy(d.to, "logbot");
    strcpy(d.fromKey, "a1b2c3d4e5f6");
    o.clear();
    encodeEvent(d, "n", o);
    CHECK(o.find("\"type\":\"dm\",\"to\":\"logbot\",\"from_key\":\"a1b2c3d4e5f6\"") != std::string::npos);

    EventRing<4> r;
    for (int i = 0; i < 3; i++) CHECK(!r.push(ev("m")));
    std::string batch;
    uint32_t last = 0;
    CHECK(encodeBatch(r, "n", 2, 4096, batch, last) == 2);
    CHECK(last == 2 && batch.front() == '[' && batch.back() == ']');
    CHECK(batch.find("\"seq\"") == std::string::npos);  // no boot id: old format
    // Two more arrive while the POST is in flight; the ring wraps and the
    // oldest entry (seq 1, still pending) is dropped.
    CHECK(!r.push(ev("m")));
    CHECK(r.push(ev("m")));
    CHECK(r.dropped() == 1 && r.size() == 4 && r.pending() == 4);
    r.markSent(last);        // delivered 1..2: only seq 2 was still there
    CHECK(r.size() == 4 && r.pending() == 3 && r.pendingAt(0).seq == 3);
    // Delivered entries are pushed out first, without counting as drops.
    CHECK(!r.push(ev("m")));
    CHECK(r.dropped() == 1 && r.at(0).seq == 3 && r.pending() == 4);
    // Byte cap keeps at least one event.
    CHECK(encodeBatch(r, "n", 8, 10, batch, last, 7) == 1 && last == 3);
    CHECK(batch.find(",\"seq\":3,\"boot\":7}") != std::string::npos);
    CHECK(backoffMs(0) == 5000 && backoffMs(1) == 10000 && backoffMs(20) == 300000);
}

static void testRingSince() {
    EventRing<4> r;
    std::string o;
    encodeSince(r, "n", 3, 0, 8, 4096, o);
    CHECK(o == "{\"node\":\"n\",\"boot\":3,\"first_seq\":1,\"last_seq\":0,\"pending\":0,"
               "\"more\":false,\"events\":[]}");
    for (int i = 0; i < 6; i++) r.push(ev("m"));   // keeps 3..6
    uint32_t last = 0;
    std::string b;
    encodeBatch(r, "n", 8, 4096, b, last, 3);
    r.markSent(last);
    CHECK(r.pending() == 0 && r.firstSeq() == 3 && r.lastSeq() == 6);
    // Delivered events are still served.
    CHECK(encodeSince(r, "n", 3, 4, 8, 4096, o) == 2);
    CHECK(o.find("\"first_seq\":3,\"last_seq\":6") != std::string::npos);
    CHECK(o.find("\"seq\":5,") != std::string::npos && o.find("\"seq\":4,") == std::string::npos);
    CHECK(o.find("\"more\":false") != std::string::npos);
    // since older than the ring returns everything left; paging sets more.
    CHECK(encodeSince(r, "n", 3, 0, 2, 4096, o) == 2);
    CHECK(o.find("\"more\":true") != std::string::npos && o.find("\"seq\":3,") != std::string::npos);
    CHECK(encodeSince(r, "n", 3, 6, 8, 4096, o) == 0);
    // skip() consumes a seq so the receiver sees a gap.
    r.skip();
    r.push(ev("m"));
    CHECK(r.lastSeq() == 8 && r.at(r.size() - 1).seq == 8);
}

static void testNodeEvents() {
    Event e;
    e.type = EventType::kNode;
    strcpy(e.from, "bob \"x\"");
    for (int i = 0; i < 32; i++) e.obs.pub[i] = (uint8_t)i;
    e.obs.role = 2;
    e.obs.sigValid = true;
    e.obs.pathHashSize = 1;
    e.obs.pathLen = 2;
    e.obs.path[0] = 0xa1;
    e.obs.path[1] = 0x0b;
    e.obs.hasLoc = true;
    e.obs.lat = 52.5f;
    e.obs.lon = 4.25f;
    e.ts = 1700000001;
    e.rssi = -90;
    e.snr = -3.5f;
    e.hops = 2;
    e.id = 0x01020304;
    e.seq = 9;
    std::string o;
    encodeEvent(e, "home-a", o, 4);
    CHECK(o == "{\"type\":\"node\",\"key\":\"000102030405060708090a0b0c0d0e0f"
               "101112131415161718191a1b1c1d1e1f\",\"name\":\"bob \\\"x\\\"\",\"role\":2,"
               "\"adv_ts\":1700000001,\"sig_valid\":true,\"via_lan\":false,\"path\":\"a10b\","
               "\"path_hash_size\":1,\"lat\":52.500000,\"lon\":4.250000,\"ts\":1700000001,"
               "\"rssi\":-90,\"snr\":-3.50,\"hops\":2,\"id\":\"01020304\",\"node\":\"home-a\","
               "\"seq\":9,\"boot\":4}");
    // No location member without a location, nor for garbage values.
    e.obs.hasLoc = false;
    o.clear();
    encodeEvent(e, "n", o);
    CHECK(o.find("\"lat\"") == std::string::npos);
    e.obs.hasLoc = true;
    e.obs.lat = 200;
    o.clear();
    encodeEvent(e, "n", o);
    CHECK(o.find("\"lat\"") == std::string::npos);
    {
        // Planned WiFi-off event (power.h `power wifi`).
        Event w;
        w.type = EventType::kWifi;
        w.wifi.off = 1;
        w.wifi.reason = 3;
        w.wifi.maxS = 21600;
        std::string wo;
        encodeEvent(w, "n", wo);
        CHECK(wo.find("\"type\":\"wifi\",\"state\":\"off\",\"reason\":\"night\",\"max_s\":21600") != std::string::npos);
        w.wifi.off = 0;
        w.wifi.reason = 2;
        w.wifi.maxS = 0;
        wo.clear();
        encodeEvent(w, "n", wo);
        CHECK(wo.find("\"state\":\"on\",\"reason\":\"auto\",\"max_s\":0") != std::string::npos);
    }
    // An oversized path length is clamped to the buffer.
    e.obs.pathLen = 200;
    o.clear();
    encodeEvent(e, "n", o);
    CHECK(o.find("\"path\":\"") != std::string::npos);
    size_t p = o.find("\"path\":\"") + 8;
    CHECK(o.find('"', p) - p == 2 * kMaxPathBytes);

    NodeSnap s;
    s.hasKey = false;
    s.hash = 0xab;
    strcpy(s.name, "rpt");
    s.ageS = 12;
    s.snr = 0.0f / 0.0f;
    o.clear();
    encodeNodeSnap(s, o);
    CHECK(o == "{\"key\":\"ab\",\"name\":\"rpt\",\"has_key\":false,\"role\":0,\"adv_ts\":0,"
               "\"age_s\":12,\"rssi\":0,\"snr\":0.00,\"hops\":0,\"sig_valid\":false}");
}

static void testNodeRate() {
    NodeRate<2> r;
    uint8_t a[8] = {1}, b[8] = {2}, c[8] = {3};
    uint32_t sa = nodeSig("a", 1, false, 0, 0);
    CHECK(r.allow(a, sa, 1000, 300000));            // first sighting
    CHECK(!r.allow(a, sa, 2000, 300000));           // too soon
    CHECK(r.allow(a, nodeSig("a2", 1, false, 0, 0), 3000, 300000));  // renamed
    CHECK(!r.allow(a, nodeSig("a2", 1, false, 0, 0), 4000, 300000));
    CHECK(r.allow(a, nodeSig("a2", 1, false, 0, 0), 303000, 300000));  // interval passed
    CHECK(r.allow(b, 7, 303500, 300000));
    CHECK(r.allow(c, 7, 304000, 300000));           // evicts a (oldest)
    CHECK(!r.allow(b, 7, 304500, 300000));
    CHECK(r.allow(a, nodeSig("a2", 1, false, 0, 0), 305000, 300000));  // forgotten: first again
    // Location: a move of a few metres is not a change, a real one is.
    CHECK(nodeSig("x", 1, true, 52.00001f, 4.0f) == nodeSig("x", 1, true, 52.00002f, 4.0f));
    CHECK(nodeSig("x", 1, true, 52.0f, 4.0f) != nodeSig("x", 1, true, 52.01f, 4.0f));
    CHECK(nodeSig("x", 1, false, 0, 0) != nodeSig("x", 2, false, 0, 0));
}

static void testQuery() {
    uint32_t v = 99;
    CHECK(queryUint("/events?since=42", "since", v) && v == 42);
    CHECK(queryUint("/nodes?offset=16&limit=8", "limit", v) && v == 8);
    CHECK(queryUint("/nodes?offset=16&limit=8", "offset", v) && v == 16);
    CHECK(!queryUint("/nodes?xlimit=8", "limit", v));
    CHECK(!queryUint("/nodes", "limit", v));
    CHECK(!queryUint("/nodes?limit=", "limit", v));
    CHECK(!queryUint("/nodes?limit=-1", "limit", v));
    CHECK(!queryUint("/nodes?limit=99999999999", "limit", v));
    CHECK(queryUint("/e?since=4294967295", "since", v) && v == 4294967295u);
    CHECK(pathOnly("/events?since=1") == "/events" && pathOnly("/status") == "/status");
}

static void testUrl() {
    Url u;
    CHECK(parseUrl("http://192.168.1.10:8000/ingest", u));
    CHECK(!u.https && u.host == "192.168.1.10" && u.port == 8000 && u.path == "/ingest");
    CHECK(parseUrl("https://logger.local", u) && u.https && u.port == 443 && u.path == "/");
    CHECK(!parseUrl("ftp://x/", u));
    CHECK(!parseUrl("http://user@host/", u));
    CHECK(!parseUrl("http://host:0/", u));
    CHECK(!parseUrl("http://host:70000/", u));
    CHECK(!parseUrl("http:///x", u));
    CHECK(!parseUrl("http://h/a b", u));
    uint8_t ip[4];
    CHECK(parseIpv4("10.0.0.1", ip) && isPrivateIpv4(ip));
    CHECK(parseIpv4("172.31.2.3", ip) && isPrivateIpv4(ip));
    CHECK(parseIpv4("172.32.2.3", ip) && !isPrivateIpv4(ip));
    CHECK(parseIpv4("8.8.8.8", ip) && !isPrivateIpv4(ip));
    CHECK(!parseIpv4("1.2.3", ip) && !parseIpv4("1.2.3.256", ip) && !parseIpv4("1.2.3.4x", ip));
}

static void testAuthRate() {
    CHECK(bearerMatches("Bearer s3cret", "s3cret"));
    CHECK(!bearerMatches("Bearer s3cre", "s3cret"));
    CHECK(!bearerMatches("Bearer s3cretX", "s3cret"));
    CHECK(!bearerMatches("bearer s3cret", "s3cret"));
    CHECK(!bearerMatches("Bearer ", ""));
    CHECK(!bearerMatches("", "s3cret"));

    TokenBucket b(3, 10000);
    CHECK(b.take(1000) && b.take(1000) && b.take(1000));
    CHECK(!b.take(5000));
    CHECK(b.take(11000));
    CHECK(!b.take(11001));
    CHECK(b.take(100000) && b.take(100000) && b.take(100000) && !b.take(100000));

    CHECK(listHas("#a, #b ,c", "#b") && listHas("#a,#b", "#a") && !listHas("#ab", "#a"));
    CHECK(channelAllowed("#a", "#a", false, false));
    CHECK(channelAllowed("*", "#zz", false, false));
    CHECK(!channelAllowed("*", "Public", true, true));        // "*" never covers Public
    CHECK(!channelAllowed("Public", "Public", true, false));  // not explicitly allowed
    CHECK(channelAllowed("Public", "Public", true, true));
    CHECK(!channelAllowed("", "#a", false, false));
}

static void testRequest() {
    const char* req = "POST /send HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer tok\r\n"
                      "Content-Length: 5\r\n\r\nhello";
    Request r;
    CHECK(parseRequest(req, strlen(req), r) == Parse::kOk);
    CHECK(r.method == "POST" && r.path == "/send" && r.auth == "Bearer tok" && r.body == "hello");
    CHECK(parseRequest(req, strlen(req) - 1, r) == Parse::kIncomplete);
    CHECK(parseRequest(req, 20, r) == Parse::kIncomplete);
    const char* get = "GET /status HTTP/1.0\r\n\r\n";
    CHECK(parseRequest(get, strlen(get), r) == Parse::kOk && r.body.empty());
    const char* bad = "garbage\r\n\r\n";
    CHECK(parseRequest(bad, strlen(bad), r) == Parse::kBad);
    const char* chunked = "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n";
    CHECK(parseRequest(chunked, strlen(chunked), r) == Parse::kBad);
    const char* huge = "POST / HTTP/1.1\r\nContent-Length: 99999\r\n\r\n";
    CHECK(parseRequest(huge, strlen(huge), r) == Parse::kTooLarge);
    const char* dup = "POST / HTTP/1.1\r\nContent-Length: 1\r\ncontent-length: 2\r\n\r\nab";
    CHECK(parseRequest(dup, strlen(dup), r) == Parse::kBad);
    std::string big(kMaxRequest + 1, 'a');
    CHECK(parseRequest(big.data(), big.size(), r) == Parse::kTooLarge);

    SendRequest s;
    std::string err;
    CHECK(parseSendJson("{\"identity\":\"bot\",\"to\":\"a1b2\",\"text\":\"hi \\u00e9 \\ud83d\\ude00\"}", s, err));
    CHECK(s.identity == "bot" && s.to == "a1b2" && s.channel.empty() && s.text == "hi \xc3\xa9 \xf0\x9f\x98\x80");
    CHECK(parseSendJson(" {\"channel\":\"#t\",\"identity\":\"bot\",\"text\":\"x\",\"extra\":\"y\"} ", s, err));
    CHECK(s.channel == "#t");
    CHECK(!parseSendJson("{\"identity\":\"bot\",\"to\":\"a1\",\"channel\":\"#t\",\"text\":\"x\"}", s, err));
    CHECK(!parseSendJson("{\"identity\":\"bot\",\"text\":\"x\"}", s, err));
    CHECK(!parseSendJson("{\"identity\":\"bot\",\"to\":\"a1\"}", s, err));
    CHECK(!parseSendJson("{\"identity\":\"bot\",\"to\":\"a1\",\"text\":1}", s, err));
    CHECK(!parseSendJson("{\"identity\":\"bot\",\"to\":\"a1\",\"text\":\"x\",\"text\":\"y\"}", s, err));
    CHECK(!parseSendJson("{\"identity\":\"bot\",\"to\":\"a1\",\"text\":\"x\"} x", s, err));
    CHECK(!parseSendJson("{\"identity\":\"bot\",\"to\":\"a1\",\"text\":\"\\u0000\"}", s, err));
    CHECK(!parseSendJson("{\"identity\":\"bot\",\"to\":\"a1\",\"text\":\"\\ud800\"}", s, err));
    CHECK(!parseSendJson("[]", s, err));
    CHECK(!parseSendJson("{\"identity\":\"bot\",\"to\":\"a1\",\"text\":\"x\"", s, err));
}

static void testIdents() {
    CHECK(validIdentName("logbot") && validIdentName("a.b-c_9"));
    CHECK(!validIdentName("") && !validIdentName("has space") && !validIdentName("seventeen-chars-x"));
    uint8_t b[6];
    CHECK(parseHex("a1B2", b, sizeof(b)) == 2 && b[0] == 0xa1 && b[1] == 0xb2);
    CHECK(parseHex("a1b", b, sizeof(b)) == 0 && parseHex("zz", b, sizeof(b)) == 0);
    CHECK(parseHex("00112233445566", b, sizeof(b)) == 0);
    uint8_t pubs[3][32] = {};
    pubs[0][0] = 0x11; pubs[1][0] = 0x22; pubs[2][0] = 0x11;
    CHECK(nextIdentForHash(pubs, 3, 0x11, -1) == 0);
    CHECK(nextIdentForHash(pubs, 3, 0x11, 0) == 2);
    CHECK(nextIdentForHash(pubs, 3, 0x11, 2) == -1);
    CHECK(nextIdentForHash(pubs, 3, 0x33, -1) == -1);
    ReplayRing rr;
    CHECK(!rr.seen(1, 100) && rr.seen(1, 100) && !rr.seen(2, 100));
    for (uint32_t i = 0; i < 16; i++) rr.seen(9, 1000 + i);
    CHECK(!rr.seen(1, 100));  // evicted after 16 newer entries
}

int main() {
    testUtf8();
    testEvents();
    testRingSince();
    testNodeEvents();
    testNodeRate();
    testQuery();
    testUrl();
    testAuthRate();
    testRequest();
    testIdents();
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("home_api: all tests passed\n");
    return 0;
}
