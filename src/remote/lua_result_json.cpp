#include "lua_result_json.h"

#include <cstdio>
#include <cstring>

namespace remote_json {
namespace {

constexpr int kMaxDepth = 5;

// Bounded output buffer. `reserve` counts the closing bytes ('"', ']', '}')
// already promised to open strings and containers, so a closer always fits
// once its opener was written.
struct Writer {
    char* buf;
    size_t cap;
    size_t pos = 0;
    size_t reserve = 0;
    bool full = false;

    bool fits(size_t n) const { return !full && pos + reserve + n <= cap; }

    bool put(const char* s, size_t n) {
        if (!fits(n)) { full = true; return false; }
        memcpy(buf + pos, s, n);
        pos += n;
        return true;
    }
    bool put(char c) { return put(&c, 1); }

    // Writes an opener and reserves room for its closer.
    bool open(char c) {
        if (!fits(2)) { full = true; return false; }
        buf[pos++] = c;
        reserve++;
        return true;
    }
    void close(char c) {
        reserve--;
        buf[pos++] = c;
    }
};

// Writes a JSON string, cutting it short (but still closing it) when the
// buffer fills. Returns false only if not even the empty string fitted.
bool writeString(Writer& w, const char* s, size_t len) {
    if (!w.open('"')) return false;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        char esc[8];
        size_t n;
        if (c == '"' || c == '\\') { esc[0] = '\\'; esc[1] = (char)c; n = 2; }
        else if (c == '\n') { esc[0] = '\\'; esc[1] = 'n'; n = 2; }
        else if (c == '\r') { esc[0] = '\\'; esc[1] = 'r'; n = 2; }
        else if (c == '\t') { esc[0] = '\\'; esc[1] = 't'; n = 2; }
        else if (c < 0x20) { n = (size_t)snprintf(esc, sizeof esc, "\\u%04x", c); }
        else { esc[0] = (char)c; n = 1; }
        if (!w.put(esc, n)) break;
    }
    w.close('"');
    return true;
}

bool writeCString(Writer& w, const char* s) { return writeString(w, s, strlen(s)); }

bool writeRaw(Writer& w, const char* s) { return w.put(s, strlen(s)); }

bool writeNumber(Writer& w, lua_State* L, int index) {
    char tmp[48];
    int n = lua_isinteger(L, index)
        ? snprintf(tmp, sizeof tmp, "%lld", (long long)lua_tointeger(L, index))
        : snprintf(tmp, sizeof tmp, "%g", (double)lua_tonumber(L, index));
    if (n < 0 || (size_t)n >= sizeof tmp) return false;
    return w.put(tmp, (size_t)n);
}

bool writeValue(Writer& w, lua_State* L, int index, int depth);

// Object keys are always strings; numbers are formatted, anything else is
// named by its type.
bool writeKey(Writer& w, lua_State* L, int index) {
    int t = lua_type(L, index);
    if (t == LUA_TSTRING) {
        size_t len = 0;
        const char* s = lua_tolstring(L, index, &len);
        return writeString(w, s, len);
    }
    char tmp[48];
    if (t == LUA_TNUMBER) {
        if (lua_isinteger(L, index)) snprintf(tmp, sizeof tmp, "%lld", (long long)lua_tointeger(L, index));
        else snprintf(tmp, sizeof tmp, "%g", (double)lua_tonumber(L, index));
    } else {
        snprintf(tmp, sizeof tmp, "<%s>", lua_typename(L, t));
    }
    return writeCString(w, tmp);
}

bool writeTable(Writer& w, lua_State* L, int index, int depth) {
    index = lua_absindex(L, index);
    if (depth > kMaxDepth) return writeCString(w, "<nested>");
    if (!lua_checkstack(L, 4)) return writeCString(w, "<nested>");

    // Array-like: keys are exactly 1..n.
    lua_Integer arrayLen = 0;
    bool isArray = true;
    lua_pushnil(L);
    while (lua_next(L, index) != 0) {
        if (!lua_isinteger(L, -2) || lua_tointeger(L, -2) != arrayLen + 1) {
            isArray = false;
            lua_pop(L, 2);
            break;
        }
        arrayLen++;
        lua_pop(L, 1);
    }

    if (isArray && arrayLen > 0) {
        if (!w.open('[')) return false;
        for (lua_Integer i = 1; i <= arrayLen && !w.full; i++) {
            size_t mark = w.pos;
            lua_rawgeti(L, index, i);
            bool ok = (i == 1 || w.put(',')) && writeValue(w, L, lua_gettop(L), depth + 1);
            lua_pop(L, 1);
            if (!ok) { w.pos = mark; break; }
        }
        w.close(']');
        return true;
    }

    if (!w.open('{')) return false;
    bool first = true;
    lua_pushnil(L);
    while (lua_next(L, index) != 0) {
        size_t mark = w.pos;
        bool ok = !w.full && (first || w.put(',')) && writeKey(w, L, -2) && !w.full &&
                  w.put(':') && writeValue(w, L, lua_gettop(L), depth + 1);
        if (!ok) {
            w.pos = mark;
            lua_pop(L, 2);  // value and key: iteration stops here
            break;
        }
        first = false;
        lua_pop(L, 1);
        if (w.full) { lua_pop(L, 1); break; }
    }
    w.close('}');
    return true;
}

// Returns false when nothing was written for the value (no room at all).
bool writeValue(Writer& w, lua_State* L, int index, int depth) {
    int t = lua_type(L, index);
    switch (t) {
        case LUA_TNIL: return writeRaw(w, "null");
        case LUA_TBOOLEAN: return writeRaw(w, lua_toboolean(L, index) ? "true" : "false");
        case LUA_TNUMBER: return writeNumber(w, L, index);
        case LUA_TSTRING: {
            size_t len = 0;
            const char* s = lua_tolstring(L, index, &len);
            return writeString(w, s, len);
        }
        case LUA_TTABLE: return writeTable(w, L, index, depth);
        default: {
            char tmp[48];
            snprintf(tmp, sizeof tmp, "<%s>", lua_typename(L, t));
            return writeCString(w, tmp);
        }
    }
}

}  // namespace

size_t serialize(lua_State* L, int first, int count, char* buf, size_t cap) {
    if (!buf || cap == 0 || count <= 0) return 0;
    first = lua_absindex(L, first);
    Writer w{buf, cap};
    if (count == 1) {
        writeValue(w, L, first, 0);
        return w.pos;
    }
    if (!w.open('[')) return 0;
    for (int i = 0; i < count && !w.full; i++) {
        size_t mark = w.pos;
        if (!((i == 0 || w.put(',')) && writeValue(w, L, first + i, 0))) { w.pos = mark; break; }
    }
    w.close(']');
    return w.pos;
}

}  // namespace remote_json
