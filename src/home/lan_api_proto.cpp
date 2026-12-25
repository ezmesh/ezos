#include "lan_api_proto.h"

#include <cstdio>
#include <cstring>

namespace lanapi {

namespace {

// Length of the valid UTF-8 sequence at p (n bytes left), 0 if invalid.
size_t utf8SeqLen(const uint8_t* p, size_t n) {
    uint8_t c = p[0];
    if (c < 0x80) return 1;
    size_t len;
    uint32_t cp;
    if ((c & 0xE0) == 0xC0) { len = 2; cp = c & 0x1F; }
    else if ((c & 0xF0) == 0xE0) { len = 3; cp = c & 0x0F; }
    else if ((c & 0xF8) == 0xF0) { len = 4; cp = c & 0x07; }
    else return 0;
    if (len > n) return 0;
    for (size_t i = 1; i < len; i++) {
        if ((p[i] & 0xC0) != 0x80) return 0;
        cp = (cp << 6) | (p[i] & 0x3F);
    }
    if ((len == 2 && cp < 0x80) || (len == 3 && cp < 0x800) || (len == 4 && cp < 0x10000)) return 0;
    if (cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return 0;
    return len;
}

void appendUtf8(std::string& out, uint32_t cp) {
    if (cp < 0x80) {
        out += (char)cp;
    } else if (cp < 0x800) {
        out += (char)(0xC0 | (cp >> 6));
        out += (char)(0x80 | (cp & 0x3F));
    } else if (cp < 0x10000) {
        out += (char)(0xE0 | (cp >> 12));
        out += (char)(0x80 | ((cp >> 6) & 0x3F));
        out += (char)(0x80 | (cp & 0x3F));
    } else {
        out += (char)(0xF0 | (cp >> 18));
        out += (char)(0x80 | ((cp >> 12) & 0x3F));
        out += (char)(0x80 | ((cp >> 6) & 0x3F));
        out += (char)(0x80 | (cp & 0x3F));
    }
}

bool ieq(const char* a, size_t alen, const char* b) {
    size_t blen = strlen(b);
    if (alen != blen) return false;
    for (size_t i = 0; i < alen; i++) {
        char x = a[i], y = b[i];
        if (x >= 'A' && x <= 'Z') x = (char)(x - 'A' + 'a');
        if (y >= 'A' && y <= 'Z') y = (char)(y - 'A' + 'a');
        if (x != y) return false;
    }
    return true;
}

int hexVal(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

}  // namespace

size_t sanitizeUtf8(const uint8_t* in, size_t n, char* out, size_t cap) {
    if (cap == 0) return 0;
    size_t o = 0, i = 0;
    while (i < n) {
        size_t len = utf8SeqLen(in + i, n - i);
        const uint8_t* src = in + i;
        uint8_t repl;
        if (len == 0) {
            repl = '?';
            src = &repl;
            len = 1;
            i += 1;
        } else {
            i += len;
            if (len == 1) {
                uint8_t c = src[0];
                if (c == '\t' || c == '\n' || c == '\r') { repl = ' '; src = &repl; }
                else if (c < 0x20 || c == 0x7F) { repl = '?'; src = &repl; }
            }
        }
        if (o + len + 1 > cap) break;
        memcpy(out + o, src, len);
        o += len;
    }
    out[o] = '\0';
    return o;
}

size_t utf8Prefix(const char* s, size_t len, size_t maxBytes) {
    if (len <= maxBytes) return len;
    size_t n = maxBytes;
    while (n > 0 && ((uint8_t)s[n] & 0xC0) == 0x80) n--;
    return n;
}

void jsonString(std::string& out, const char* s) {
    out += '"';
    for (const char* p = s; *p; p++) {
        unsigned char c = (unsigned char)*p;
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20 || c == 0x7F) {
                    char b[8];
                    snprintf(b, sizeof(b), "\\u%04x", c);
                    out += b;
                } else {
                    out += (char)c;
                }
        }
    }
    out += '"';
}

void encodeEvent(const Event& e, const char* node, std::string& out) {
    char num[128];
    out += "{\"type\":";
    if (e.type == EventType::kChannel) {
        out += "\"chan\",\"channel\":";
        jsonString(out, e.channel);
    } else {
        out += "\"dm\",\"to\":";
        jsonString(out, e.to);
        out += ",\"from_key\":";
        jsonString(out, e.fromKey);
    }
    out += ",\"from\":";
    jsonString(out, e.from);
    out += ",\"text\":";
    jsonString(out, e.text);
    float snr = e.snr;
    if (!(snr == snr) || snr > 100 || snr < -100) snr = 0;  // NaN / garbage guard
    snprintf(num, sizeof(num), ",\"ts\":%lu,\"rssi\":%d,\"snr\":%.2f,\"hops\":%u,\"id\":\"%08lx\"",
             (unsigned long)e.ts, (int)e.rssi, (double)snr, (unsigned)e.hops, (unsigned long)e.id);
    out += num;
    out += ",\"node\":";
    jsonString(out, node ? node : "");
    out += '}';
}

uint32_t backoffMs(uint32_t failures) {
    uint32_t ms = 5000;
    for (uint32_t i = 0; i < failures && ms < 300000; i++) ms *= 2;
    return ms > 300000 ? 300000 : ms;
}

bool parseUrl(const char* s, Url& out) {
    out = Url();
    const char* p;
    if (strncmp(s, "http://", 7) == 0) { p = s + 7; out.port = 80; }
    else if (strncmp(s, "https://", 8) == 0) { p = s + 8; out.https = true; out.port = 443; }
    else return false;
    const char* hostEnd = p;
    while (*hostEnd && *hostEnd != ':' && *hostEnd != '/' && *hostEnd != '?') {
        char c = *hostEnd;
        bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                  c == '.' || c == '-';
        if (!ok) return false;  // userinfo ('@'), IPv6 brackets, spaces
        hostEnd++;
    }
    if (hostEnd == p || hostEnd - p > 63) return false;
    out.host.assign(p, hostEnd - p);
    p = hostEnd;
    if (*p == ':') {
        p++;
        uint32_t port = 0;
        const char* d = p;
        while (*p >= '0' && *p <= '9') { port = port * 10 + (uint32_t)(*p - '0'); if (port > 65535) return false; p++; }
        if (p == d || port == 0) return false;
        out.port = (uint16_t)port;
    }
    if (*p == '\0') { out.path = "/"; return true; }
    if (*p != '/' && *p != '?') return false;
    for (const char* q = p; *q; q++) {
        if ((unsigned char)*q <= 0x20 || (unsigned char)*q >= 0x7F) return false;
    }
    out.path = (*p == '?') ? std::string("/") + p : std::string(p);
    return out.path.size() <= 128;
}

bool parseIpv4(const char* s, uint8_t out[4]) {
    for (int i = 0; i < 4; i++) {
        if (*s < '0' || *s > '9') return false;
        uint32_t v = 0;
        int digits = 0;
        while (*s >= '0' && *s <= '9') {
            v = v * 10 + (uint32_t)(*s - '0');
            if (++digits > 3 || v > 255) return false;
            s++;
        }
        out[i] = (uint8_t)v;
        if (i < 3) {
            if (*s != '.') return false;
            s++;
        }
    }
    return *s == '\0';
}

bool bearerMatches(const char* header, const std::string& token) {
    if (token.empty() || !header) return false;
    if (strncmp(header, "Bearer ", 7) != 0) return false;
    const char* given = header + 7;
    size_t glen = strlen(given);
    // Compare over the token's length; a length mismatch still costs the
    // same time and fails.
    uint8_t diff = glen == token.size() ? 0 : 1;
    for (size_t i = 0; i < token.size(); i++) {
        uint8_t g = i < glen ? (uint8_t)given[i] : 0;
        diff |= (uint8_t)(g ^ (uint8_t)token[i]);
    }
    return diff == 0;
}

bool listHas(const std::string& csv, const char* name) {
    size_t i = 0;
    while (i <= csv.size()) {
        size_t j = csv.find(',', i);
        if (j == std::string::npos) j = csv.size();
        size_t a = i, b = j;
        while (a < b && csv[a] == ' ') a++;
        while (b > a && csv[b - 1] == ' ') b--;
        if (b > a && csv.compare(a, b - a, name) == 0 && strlen(name) == b - a) return true;
        i = j + 1;
    }
    return false;
}

bool channelAllowed(const std::string& csv, const char* name, bool isPublic, bool allowPublic) {
    if (isPublic) return allowPublic && listHas(csv, name);
    return listHas(csv, name) || listHas(csv, "*");
}

Parse parseRequest(const char* buf, size_t len, Request& out) {
    if (len > kMaxRequest) return Parse::kTooLarge;
    const char* end = nullptr;
    for (size_t i = 0; i + 3 < len; i++) {
        if (buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n') {
            end = buf + i;
            break;
        }
    }
    if (!end) return len >= kMaxRequest ? Parse::kTooLarge : Parse::kIncomplete;
    out = Request();
    // Request line: METHOD SP PATH SP HTTP/1.x
    const char* p = buf;
    const char* eol = (const char*)memchr(p, '\r', end - p);
    if (!eol) eol = end;
    const char* sp1 = (const char*)memchr(p, ' ', eol - p);
    if (!sp1) return Parse::kBad;
    const char* sp2 = (const char*)memchr(sp1 + 1, ' ', eol - sp1 - 1);
    if (!sp2) return Parse::kBad;
    out.method.assign(p, sp1 - p);
    out.path.assign(sp1 + 1, sp2 - sp1 - 1);
    if (strncmp(sp2 + 1, "HTTP/1.", 7) != 0 || out.method.empty() || out.path.empty() ||
            out.path[0] != '/') {
        return Parse::kBad;
    }
    long contentLength = -1;
    p = eol;
    while (p < end) {
        p += 2;  // skip CRLF
        const char* le = (const char*)memchr(p, '\r', end - p);
        if (!le) le = end;
        const char* colon = (const char*)memchr(p, ':', le - p);
        if (colon) {
            const char* v = colon + 1;
            while (v < le && (*v == ' ' || *v == '\t')) v++;
            const char* ve = le;
            while (ve > v && (ve[-1] == ' ' || ve[-1] == '\t')) ve--;
            size_t klen = colon - p;
            if (ieq(p, klen, "content-length")) {
                if (contentLength >= 0 || v == ve) return Parse::kBad;
                long n = 0;
                for (const char* d = v; d < ve; d++) {
                    if (*d < '0' || *d > '9') return Parse::kBad;
                    n = n * 10 + (*d - '0');
                    if (n > (long)kMaxRequest) return Parse::kTooLarge;
                }
                contentLength = n;
            } else if (ieq(p, klen, "authorization")) {
                out.auth.assign(v, ve - v);
            } else if (ieq(p, klen, "transfer-encoding")) {
                return Parse::kBad;  // chunked bodies are not supported
            }
        } else if (le > p) {
            return Parse::kBad;
        }
        p = le;
    }
    size_t bodyStart = (end - buf) + 4;
    size_t want = contentLength < 0 ? 0 : (size_t)contentLength;
    if (bodyStart + want > kMaxRequest) return Parse::kTooLarge;
    if (len < bodyStart + want) return Parse::kIncomplete;
    out.body.assign(buf + bodyStart, want);
    return Parse::kOk;
}

namespace {

void skipWs(const std::string& s, size_t& i) {
    while (i < s.size() && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n')) i++;
}

bool readJsonString(const std::string& s, size_t& i, std::string& out) {
    if (i >= s.size() || s[i] != '"') return false;
    i++;
    out.clear();
    while (i < s.size()) {
        unsigned char c = (unsigned char)s[i++];
        if (c == '"') return true;
        if (c < 0x20) return false;
        if (c != '\\') { out += (char)c; continue; }
        if (i >= s.size()) return false;
        char e = s[i++];
        switch (e) {
            case '"': out += '"'; break;
            case '\\': out += '\\'; break;
            case '/': out += '/'; break;
            case 'b': out += '\b'; break;
            case 'f': out += '\f'; break;
            case 'n': out += '\n'; break;
            case 'r': out += '\r'; break;
            case 't': out += '\t'; break;
            case 'u': {
                auto hex4 = [&](uint32_t& v) {
                    if (i + 4 > s.size()) return false;
                    v = 0;
                    for (int k = 0; k < 4; k++) {
                        int h = hexVal(s[i++]);
                        if (h < 0) return false;
                        v = (v << 4) | (uint32_t)h;
                    }
                    return true;
                };
                uint32_t cp;
                if (!hex4(cp)) return false;
                if (cp >= 0xD800 && cp <= 0xDBFF) {
                    uint32_t lo;
                    if (i + 2 > s.size() || s[i] != '\\' || s[i + 1] != 'u') return false;
                    i += 2;
                    if (!hex4(lo) || lo < 0xDC00 || lo > 0xDFFF) return false;
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                } else if (cp >= 0xDC00 && cp <= 0xDFFF) {
                    return false;
                }
                if (cp == 0) return false;  // embedded NUL
                appendUtf8(out, cp);
                break;
            }
            default:
                return false;
        }
    }
    return false;
}

}  // namespace

bool parseSendJson(const std::string& body, SendRequest& out, std::string& err) {
    out = SendRequest();
    size_t i = 0;
    skipWs(body, i);
    if (i >= body.size() || body[i] != '{') { err = "body must be a JSON object"; return false; }
    i++;
    bool seen[4] = {};
    skipWs(body, i);
    if (i < body.size() && body[i] == '}') { i++; }
    else {
        for (;;) {
            std::string key, val;
            skipWs(body, i);
            if (!readJsonString(body, i, key)) { err = "bad key"; return false; }
            skipWs(body, i);
            if (i >= body.size() || body[i] != ':') { err = "expected ':'"; return false; }
            i++;
            skipWs(body, i);
            if (!readJsonString(body, i, val)) { err = "values must be strings"; return false; }
            std::string* dst = nullptr;
            int k = -1;
            if (key == "identity") { dst = &out.identity; k = 0; }
            else if (key == "to") { dst = &out.to; k = 1; }
            else if (key == "channel") { dst = &out.channel; k = 2; }
            else if (key == "text") { dst = &out.text; k = 3; }
            if (dst) {
                if (seen[k]) { err = "duplicate key"; return false; }
                seen[k] = true;
                *dst = val;
            }
            skipWs(body, i);
            if (i < body.size() && body[i] == ',') { i++; continue; }
            if (i < body.size() && body[i] == '}') { i++; break; }
            err = "expected ',' or '}'";
            return false;
        }
    }
    skipWs(body, i);
    if (i != body.size()) { err = "trailing data"; return false; }
    if (!seen[0] || out.identity.empty()) { err = "identity required"; return false; }
    if (seen[1] == seen[2]) { err = "give exactly one of to / channel"; return false; }
    if (!seen[3] || out.text.empty()) { err = "text required"; return false; }
    return true;
}

bool validIdentName(const char* s) {
    size_t n = strlen(s);
    if (n == 0 || n > kMaxIdentName) return false;
    for (size_t i = 0; i < n; i++) {
        char c = s[i];
        bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                  c == '_' || c == '.' || c == '-';
        if (!ok) return false;
    }
    return true;
}

size_t parseHex(const char* s, uint8_t* out, size_t cap) {
    size_t n = strlen(s);
    if (n < 2 || n % 2 != 0 || n / 2 > cap) return 0;
    for (size_t i = 0; i < n / 2; i++) {
        int hi = hexVal(s[2 * i]), lo = hexVal(s[2 * i + 1]);
        if (hi < 0 || lo < 0) return 0;
        out[i] = (uint8_t)((hi << 4) | lo);
    }
    return n / 2;
}

int nextIdentForHash(const uint8_t (*pubs)[32], size_t n, uint8_t hash, int after) {
    for (size_t i = (size_t)(after + 1); i < n; i++) {
        if (pubs[i][0] == hash) return (int)i;
    }
    return -1;
}

}  // namespace lanapi
