#include "lan_api_proto.h"

#include "scope_tag.h"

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

namespace {

void appendHex(std::string& out, const uint8_t* b, size_t n) {
    static const char* kHex = "0123456789abcdef";
    for (size_t i = 0; i < n; i++) {
        out += kHex[b[i] >> 4];
        out += kHex[b[i] & 0x0F];
    }
}

float cleanSnr(float snr) {
    return (!(snr == snr) || snr > 100 || snr < -100) ? 0 : snr;  // NaN / garbage guard
}

// Location members; a coordinate that is not a finite degree value is
// left out rather than sent as garbage.
void appendLoc(std::string& out, bool hasLoc, float lat, float lon) {
    if (!hasLoc || !(lat == lat) || !(lon == lon) || lat < -90 || lat > 90 || lon < -180 || lon > 180) {
        return;
    }
    char num[64];
    snprintf(num, sizeof(num), ",\"lat\":%.6f,\"lon\":%.6f", (double)lat, (double)lon);
    out += num;
}

}  // namespace

void encodeEvent(const Event& e, const char* node, std::string& out, uint32_t boot) {
    char num[160];
    out += "{\"type\":";
    if (e.type == EventType::kNode) {
        const NodeObs& o = e.obs;
        out += "\"node\",\"key\":\"";
        appendHex(out, o.pub, sizeof(o.pub));
        out += "\",\"name\":";
        jsonString(out, e.from);
        uint8_t pl = o.pathLen > kMaxPathBytes ? kMaxPathBytes : o.pathLen;
        snprintf(num, sizeof(num), ",\"role\":%u,\"adv_ts\":%lu,\"sig_valid\":%s,\"via_lan\":%s,\"path\":\"",
                 (unsigned)o.role, (unsigned long)e.ts, o.sigValid ? "true" : "false",
                 o.viaLan ? "true" : "false");
        out += num;
        appendHex(out, o.path, pl);
        snprintf(num, sizeof(num), "\",\"path_hash_size\":%u", (unsigned)o.pathHashSize);
        out += num;
        appendLoc(out, o.hasLoc, o.lat, o.lon);
    } else if (e.type == EventType::kStats) {
        const StatsObs& t = e.stats;
        uint32_t durMs = t.durS * 1000u;
        double duty = durMs ? 100.0 * t.txAirMs / durMs : 0.0;
        snprintf(num, sizeof(num),
                 "\"stats\",\"dur\":%lu,\"up\":%lu,\"rx\":%lu,\"tx\":%lu,\"relay\":%lu,\"lan_rx\":%lu,"
                 "\"lan_tx\":%lu",
                 (unsigned long)t.durS, (unsigned long)t.upS, (unsigned long)t.rx, (unsigned long)t.tx,
                 (unsigned long)t.relay, (unsigned long)t.lanRx, (unsigned long)t.lanTx);
        out += num;
        snprintf(num, sizeof(num),
                 ",\"dup\":%lu,\"lan_supp\":%lu,\"malformed\":%lu,\"crc\":%lu,\"rx_air_ms\":%lu,"
                 "\"tx_air_ms\":%lu,\"duty\":%.3f,\"types\":[",
                 (unsigned long)t.dup, (unsigned long)t.lanSupp, (unsigned long)t.malformed,
                 (unsigned long)t.crc, (unsigned long)t.rxAirMs, (unsigned long)t.txAirMs, duty);
        out += num;
        for (int i = 0; i < 16; i++) {
            snprintf(num, sizeof(num), i ? ",%u" : "%u", (unsigned)t.types[i]);
            out += num;
        }
        snprintf(num, sizeof(num), "],\"heap\":%lu,\"heap_min\":%lu", (unsigned long)t.heap,
                 (unsigned long)t.heapMin);
        out += num;
        bool finite = t.noiseMin == t.noiseMin && t.noiseAvg == t.noiseAvg && t.noiseMax == t.noiseMax;
        if (t.noiseN > 0 && finite) {
            snprintf(num, sizeof(num), ",\"noise_n\":%lu,\"noise_min\":%.1f,\"noise_avg\":%.1f,\"noise_max\":%.1f",
                     (unsigned long)t.noiseN, (double)t.noiseMin, (double)t.noiseAvg, (double)t.noiseMax);
            out += num;
        }
        if (t.battMv > 0) {
            static const char* const kChg[] = {"unknown", "charging", "discharging", "full"};
            snprintf(num, sizeof(num), ",\"batt_mv\":%u,\"batt_pct\":%u,\"batt_chg\":\"%s\"",
                     (unsigned)t.battMv, (unsigned)t.battPct, kChg[t.battChg < 4 ? t.battChg : 0]);
            out += num;
        }
        snprintf(num, sizeof(num), ",\"fl_none\":%u,\"fl_known\":%u,\"fl_unknown\":%u",
                 (unsigned)e.floods[0], (unsigned)e.floods[1], (unsigned)e.floods[2]);
        out += num;
    } else if (e.type == EventType::kMbox) {
        snprintf(num, sizeof(num), "\"mbox\",\"n\":%lu", (unsigned long)e.mbox.n);
        out += num;
    } else if (e.type == EventType::kWifi) {
        static const char* const kReason[] = {"on", "manual", "auto", "night"};
        snprintf(num, sizeof(num), "\"wifi\",\"state\":\"%s\",\"reason\":\"%s\",\"max_s\":%lu",
                 e.wifi.off ? "off" : "on", kReason[e.wifi.reason < 4 ? e.wifi.reason : 0],
                 (unsigned long)e.wifi.maxS);
        out += num;
    } else if (e.type == EventType::kAnon) {
        const AnonObs& t = e.anon;
        uint8_t n = t.n > kAnonRows ? (uint8_t)kAnonRows : t.n;
        snprintf(num, sizeof(num), "\"anon\",\"dur\":%lu,\"up\":%lu,\"part\":%u,\"parts\":%u,\"overflow\":%u,\"rows\":[",
                 (unsigned long)t.durS, (unsigned long)t.upS, (unsigned)t.part, (unsigned)t.parts,
                 (unsigned)t.overflow);
        out += num;
        for (uint8_t i = 0; i < n; i++) {
            out += i ? ",[\"" : "[\"";
            appendHex(out, t.pub[i], 8);
            snprintf(num, sizeof(num), "\",\"%02x\",%u]", (unsigned)t.dest[i], (unsigned)t.count[i]);
            out += num;
        }
        out += ']';
    } else if (e.type == EventType::kTraffic) {
        const TrafficObs& t = e.traffic;
        uint8_t n = t.n > kTrafficRows ? (uint8_t)kTrafficRows : t.n;
        snprintf(num, sizeof(num), "\"traffic\",\"dur\":%lu,\"up\":%lu,\"part\":%u,\"parts\":%u,\"overflow\":%u,\"rows\":[",
                 (unsigned long)t.durS, (unsigned long)t.upS, (unsigned)t.part, (unsigned)t.parts,
                 (unsigned)t.overflow);
        out += num;
        for (uint8_t i = 0; i < n; i++) {
            snprintf(num, sizeof(num), i ? ",[%u,%u,%u]" : "[%u,%u,%u]", (unsigned)t.kind[i], (unsigned)t.key[i],
                     (unsigned)t.count[i]);
            out += num;
        }
        out += "],\"chans\":{";
        // e.text holds "hh=name,hh=name" (names contain neither ',' nor '=').
        const char* p = e.text;
        bool first = true;
        while (*p) {
            const char* eq = strchr(p, '=');
            if (!eq) break;
            const char* end = strchr(eq, ',');
            if (!end) end = eq + strlen(eq);
            if (eq - p == 2 && end > eq + 1) {
                std::string hh(p, 2), name(eq + 1, (size_t)(end - eq - 1));
                if (!first) out += ',';
                jsonString(out, hh.c_str());
                out += ':';
                jsonString(out, name.c_str());
                first = false;
            }
            p = *end ? end + 1 : end;
        }
        out += '}';
    } else {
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
    }
    snprintf(num, sizeof(num), ",\"ts\":%lu,\"rssi\":%d,\"snr\":%.2f,\"hops\":%u,\"id\":\"%08lx\"",
             (unsigned long)e.ts, (int)e.rssi, (double)cleanSnr(e.snr), (unsigned)e.hops,
             (unsigned long)e.id);
    out += num;
    out += ",\"node\":";
    jsonString(out, node ? node : "");
    if (e.route <= 3) {
        snprintf(num, sizeof(num), ",\"route\":\"%s\",\"tcode\":%u,\"scope\":", scopetag::routeName(e.route),
                 (unsigned)e.tcode);
        out += num;
        jsonString(out, e.scope);
    }
    if (boot != 0) {
        snprintf(num, sizeof(num), ",\"seq\":%lu,\"boot\":%lu", (unsigned long)e.seq, (unsigned long)boot);
        out += num;
    }
    out += '}';
}

uint32_t nodeSig(const char* name, uint8_t role, bool hasLoc, float lat, float lon) {
    // FNV-1a over the name, role and the location rounded to ~10 m, so
    // float noise in a re-encoded position does not count as a move.
    uint32_t h = 2166136261u;
    auto mix = [&h](uint8_t b) { h = (h ^ b) * 16777619u; };
    for (const char* p = name ? name : ""; *p; p++) mix((uint8_t)*p);
    mix(0);
    mix(role);
    mix(hasLoc ? 1 : 0);
    if (hasLoc) {
        int32_t v[2] = {(int32_t)(lat * 10000.0f), (int32_t)(lon * 10000.0f)};
        for (int32_t x : v) for (int i = 0; i < 4; i++) mix((uint8_t)(x >> (8 * i)));
    }
    return h;
}

void encodeNodeSnap(const NodeSnap& n, std::string& out) {
    char num[200];
    out += "{\"key\":\"";
    if (n.hasKey) appendHex(out, n.pub, sizeof(n.pub));
    else appendHex(out, &n.hash, 1);
    out += "\",\"name\":";
    jsonString(out, n.name);
    snprintf(num, sizeof(num),
             ",\"has_key\":%s,\"role\":%u,\"adv_ts\":%lu,\"age_s\":%lu,\"rssi\":%d,\"snr\":%.2f,"
             "\"hops\":%u,\"sig_valid\":%s",
             n.hasKey ? "true" : "false", (unsigned)n.role, (unsigned long)n.advTs,
             (unsigned long)n.ageS, (int)n.rssi, (double)cleanSnr(n.snr), (unsigned)n.hops,
             n.sigValid ? "true" : "false");
    out += num;
    appendLoc(out, n.hasLoc, n.lat, n.lon);
    out += '}';
}

bool queryUint(const std::string& path, const char* key, uint32_t& out) {
    size_t q = path.find('?');
    if (q == std::string::npos) return false;
    size_t klen = strlen(key);
    size_t i = q + 1;
    while (i < path.size()) {
        size_t amp = path.find('&', i);
        if (amp == std::string::npos) amp = path.size();
        if (amp - i > klen && path.compare(i, klen, key) == 0 && path[i + klen] == '=') {
            size_t v = i + klen + 1;
            if (v == amp || amp - v > 10) return false;
            uint64_t n = 0;
            for (size_t j = v; j < amp; j++) {
                char c = path[j];
                if (c < '0' || c > '9') return false;
                n = n * 10 + (uint64_t)(c - '0');
            }
            if (n > 0xFFFFFFFFull) return false;
            out = (uint32_t)n;
            return true;
        }
        i = amp + 1;
    }
    return false;
}

std::string pathOnly(const std::string& path) {
    size_t q = path.find('?');
    return q == std::string::npos ? path : path.substr(0, q);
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
