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
    // Two more arrive while the POST is in flight; the ring wraps.
    CHECK(!r.push(ev("m")));
    CHECK(r.push(ev("m")));  // drops seq 1
    CHECK(r.dropped() == 1 && r.size() == 4);
    r.popThrough(last);      // delivered 1..2: only seq 2 was still there
    CHECK(r.size() == 3 && r.at(0).seq == 3);
    // Byte cap keeps at least one event.
    CHECK(encodeBatch(r, "n", 8, 10, batch, last) == 1 && last == 3);
    CHECK(backoffMs(0) == 5000 && backoffMs(1) == 10000 && backoffMs(20) == 300000);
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
    testUrl();
    testAuthRate();
    testRequest();
    testIdents();
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    printf("home_api: all tests passed\n");
    return 0;
}
