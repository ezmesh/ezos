#include "ota_manifest.h"

#include <cstring>

namespace homeota {

namespace {

struct Cursor {
    const char* p;
    const char* end;
    void ws() {
        while (p < end && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')) p++;
    }
};

// Reads a JSON string at c.p (which must be '"'). Escapes are rejected:
// manifest values are URLs, hex and version strings.
bool readString(Cursor& c, std::string* out) {
    if (c.p >= c.end || *c.p != '"') return false;
    c.p++;
    const char* start = c.p;
    while (c.p < c.end && *c.p != '"') {
        if (*c.p == '\\' || (unsigned char)*c.p < 0x20) return false;
        c.p++;
    }
    if (c.p >= c.end) return false;
    if (out) out->assign(start, c.p - start);
    c.p++;
    return true;
}

// Skips any JSON value. Nested containers are skipped by depth, honouring
// strings so brackets inside them do not count.
bool skipValue(Cursor& c) {
    c.ws();
    if (c.p >= c.end) return false;
    if (*c.p == '"') return readString(c, nullptr);
    if (*c.p == '{' || *c.p == '[') {
        int depth = 0;
        while (c.p < c.end) {
            char ch = *c.p;
            if (ch == '"') {
                // Nested strings may carry escapes; skip them byte-wise.
                c.p++;
                while (c.p < c.end && *c.p != '"') c.p += (*c.p == '\\') ? 2 : 1;
                if (c.p >= c.end) return false;
                c.p++;
                continue;
            }
            if (ch == '{' || ch == '[') depth++;
            if (ch == '}' || ch == ']') {
                if (--depth == 0) { c.p++; return true; }
            }
            c.p++;
        }
        return false;
    }
    const char* start = c.p;
    while (c.p < c.end && *c.p != ',' && *c.p != '}' && *c.p != ' ' && *c.p != '\n'
           && *c.p != '\r' && *c.p != '\t') c.p++;
    return c.p > start;
}

// Positions c.p at the value of top-level `key`. With key == nullptr it
// walks the whole object instead and returns true only if it is well
// formed with nothing but whitespace after the closing brace.
bool findKey(const char* json, size_t len, const char* key, Cursor& c) {
    c.p = json;
    c.end = json + len;
    c.ws();
    if (c.p >= c.end || *c.p != '{') return false;
    c.p++;
    for (;;) {
        c.ws();
        if (c.p < c.end && *c.p == '}') {
            if (key) return false;
            c.p++;
            c.ws();
            return c.p == c.end;
        }
        std::string k;
        if (!readString(c, &k)) return false;
        c.ws();
        if (c.p >= c.end || *c.p != ':') return false;
        c.p++;
        c.ws();
        if (key && k == key) return true;
        if (!skipValue(c)) return false;
        c.ws();
        if (c.p < c.end && *c.p == ',') { c.p++; continue; }
        if (c.p < c.end && *c.p == '}') continue;
        return false;
    }
}

bool isHex(const std::string& s, size_t n) {
    if (s.size() != n) return false;
    for (char ch : s) {
        if (!((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f'))) return false;
    }
    return true;
}

// Parses "major.minor.patch" at the start of s, stopping at '+', '-' or end.
bool versionCore(const std::string& s, unsigned long v[3]) {
    size_t i = 0;
    for (int part = 0; part < 3; part++) {
        if (i >= s.size() || s[i] < '0' || s[i] > '9') return false;
        unsigned long n = 0;
        while (i < s.size() && s[i] >= '0' && s[i] <= '9') {
            n = n * 10 + (s[i] - '0');
            if (n > 1000000) return false;
            i++;
        }
        v[part] = n;
        if (part < 2) {
            if (i >= s.size() || s[i] != '.') return false;
            i++;
        }
    }
    return i == s.size() || s[i] == '+' || s[i] == '-';
}

}  // namespace

bool jsonString(const char* json, size_t len, const char* key, std::string& out) {
    Cursor c;
    if (!findKey(json, len, key, c)) return false;
    return readString(c, &out);
}

bool jsonUint(const char* json, size_t len, const char* key, uint32_t& out) {
    Cursor c;
    if (!findKey(json, len, key, c)) return false;
    uint64_t n = 0;
    const char* start = c.p;
    while (c.p < c.end && *c.p >= '0' && *c.p <= '9') {
        n = n * 10 + (*c.p - '0');
        if (n > 0xFFFFFFFFull) return false;
        c.p++;
    }
    if (c.p == start) return false;
    if (c.p < c.end && *c.p != ',' && *c.p != '}' && *c.p != ' ' && *c.p != '\n') return false;
    out = (uint32_t)n;
    return true;
}

bool parseManifest(const char* json, size_t len, Manifest& m, const char*& err) {
    m = Manifest();
    Cursor whole;
    if (!findKey(json, len, nullptr, whole)) {
        err = "json";
        return false;
    }
    unsigned long core[3];
    if (!jsonString(json, len, "version", m.version) || !versionCore(m.version, core)) {
        err = "version";
        return false;
    }
    if (!jsonString(json, len, "sha", m.sha) || !isHex(m.sha, 40)) {
        err = "sha";
        return false;
    }
    jsonString(json, len, "built_at", m.builtAt);  // optional
    if (!jsonString(json, len, "home_bin_url", m.homeUrl)
        || m.homeUrl.compare(0, 8, "https://") != 0 || m.homeUrl.size() > 300) {
        err = "home_bin_url";
        return false;
    }
    if (!jsonString(json, len, "home_sha256", m.homeSha256) || !isHex(m.homeSha256, 64)) {
        err = "home_sha256";
        return false;
    }
    if (!jsonUint(json, len, "home_size", m.homeSize) || m.homeSize < 1024
        || m.homeSize > kMaxImageSize) {
        err = "home_size";
        return false;
    }
    err = nullptr;
    return true;
}

int compareVersions(const std::string& a, const std::string& b) {
    unsigned long va[3], vb[3];
    if (!versionCore(a, va) || !versionCore(b, vb)) return -2;
    for (int i = 0; i < 3; i++) {
        if (va[i] != vb[i]) return va[i] < vb[i] ? -1 : 1;
    }
    return 0;
}

Decision decide(const std::string& curVersion, const std::string& curSha,
                const std::string& curBuiltAt, const Manifest& m) {
    bool dirty = curSha.find("-dirty") != std::string::npos;
    std::string sha = dirty ? curSha.substr(0, curSha.find("-dirty")) : curSha;
    if (sha.size() >= 7 && m.sha.compare(0, sha.size(), sha) == 0) {
        // A dirty build of the release commit holds edits the release
        // lacks: neither newer nor older, so only force replaces it.
        return dirty ? Decision::kUnknown : Decision::kUpToDate;
    }
    int cmp = compareVersions(m.version, curVersion);
    if (cmp == 1) return Decision::kNewer;
    if (cmp == -1) return Decision::kOlder;
    if (cmp == -2) return Decision::kUnknown;
    // ISO 8601 UTC timestamps of the same shape order lexicographically.
    if (curBuiltAt.size() == 20 && m.builtAt.size() == 20) {
        if (m.builtAt > curBuiltAt) return Decision::kNewer;
        if (m.builtAt < curBuiltAt) return Decision::kOlder;
    }
    return Decision::kUnknown;
}

const char* decisionName(Decision d) {
    switch (d) {
        case Decision::kUpToDate: return "uptodate";
        case Decision::kNewer: return "newer";
        case Decision::kOlder: return "older";
        default: return "unknown";
    }
}

std::string effectiveFloor(const std::string& stored, const std::string& curBuiltAt) {
    return curBuiltAt > stored ? curBuiltAt : stored;
}

Gate gate(Decision d, bool force, bool allowDowngrade, const std::string& floor,
          const Manifest& m) {
    bool below = !floor.empty() && (m.builtAt.empty() || m.builtAt < floor);
    if (below && !allowDowngrade) return Gate::kBelowFloor;
    if (d == Decision::kNewer || force || allowDowngrade) return Gate::kInstall;
    return d == Decision::kUpToDate ? Gate::kUpToDate : Gate::kNotNewer;
}

const char* gateName(Gate g) {
    switch (g) {
        case Gate::kInstall: return "install";
        case Gate::kUpToDate: return "uptodate";
        case Gate::kNotNewer: return "notnewer";
        default: return "belowfloor";
    }
}

}  // namespace homeota
