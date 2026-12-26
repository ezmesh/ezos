// ez.mesh.spam_* -- relay spam filter (src/mesh/spam_filter.h).
// The filter only gates packets this node repeats in repeater mode; it
// never touches our own sends or packets we handle locally.

#include "spam_bindings.h"
#include "../lua_bindings.h"
#include "../../mesh/spam_filter.h"

#include <cstring>
#include <ctime>

namespace {

const char* const kModes[] = {"off", "block", "allow", nullptr};
const char* const kChan[] = {"all", "none", "first_hop", nullptr};

// Wall clock, or 0 while it is unset (before 2024).
uint32_t unixNow() {
    time_t t = time(nullptr);
    return t >= 1704067200 && t < 0x7FFFFFFF ? (uint32_t)t : 0;
}

bool parseKey(const char* hex, uint8_t* out, size_t& len) {
    size_t n = hex ? strlen(hex) : 0;
    if (n % 2 || !(n == 64 || (n >= 2 && n <= 6))) return false;
    for (size_t i = 0; i < n / 2; i++) {
        unsigned v = 0;
        for (int j = 0; j < 2; j++) {
            char c = hex[i * 2 + j];
            v <<= 4;
            if (c >= '0' && c <= '9') v |= c - '0';
            else if (c >= 'a' && c <= 'f') v |= c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') v |= c - 'A' + 10;
            else return false;
        }
        out[i] = (uint8_t)v;
    }
    len = n / 2;
    return true;
}

void pushHex(lua_State* L, const uint8_t* b, size_t n) {
    char s[65];
    static const char* d = "0123456789abcdef";
    for (size_t i = 0; i < n; i++) { s[i * 2] = d[b[i] >> 4]; s[i * 2 + 1] = d[b[i] & 15]; }
    lua_pushlstring(L, s, n * 2);
}

int intField(lua_State* L, int idx, const char* name, int lo, int hi, int cur) {
    lua_getfield(L, idx, name);
    if (lua_isnil(L, -1)) { lua_pop(L, 1); return cur; }
    lua_Integer v = luaL_checkinteger(L, -1);
    lua_pop(L, 1);
    if (v < lo || v > hi) luaL_error(L, "%s must be %d..%d", name, lo, hi);
    return (int)v;
}

}  // namespace

// @lua ez.mesh.spam_config(changes?) -> table
// @brief Read, and optionally change, the relay spam filter settings
// @description Changes apply at once and are not saved; persist with
// spam_export(). Fields: mode ("off" | "block" | "allow"), chan (allow
// mode only: which channel floods to relay, "all" | "none" | "first_hop"),
// malformed (drop payloads shorter than their type's header), advert_burst
// and advert_refill_s (ADVERTs per pubkey: burst, then one per refill
// seconds; burst 0 = off), src_burst and src_per_min (packets per src_hash
// or first relay; burst 0 = off).
// @param changes Optional table with any of the fields above
// @return Table with every field
// @example
// ez.mesh.spam_config({ mode = "block", src_burst = 20 })
// @end
LUA_FUNCTION(l_mesh_spam_config) {
    spam::Config& c = spam::instance().config();
    if (lua_istable(L, 1)) {
        spam::Config n = c;
        lua_getfield(L, 1, "mode");
        if (!lua_isnil(L, -1)) n.mode = (spam::Mode)luaL_checkoption(L, -1, nullptr, kModes);
        lua_pop(L, 1);
        lua_getfield(L, 1, "chan");
        if (!lua_isnil(L, -1)) n.chan = (spam::ChanPolicy)luaL_checkoption(L, -1, nullptr, kChan);
        lua_pop(L, 1);
        lua_getfield(L, 1, "malformed");
        if (!lua_isnil(L, -1)) n.dropMalformed = lua_toboolean(L, -1);
        lua_pop(L, 1);
        n.advertBurst = (uint8_t)intField(L, 1, "advert_burst", 0, 255, n.advertBurst);
        n.advertRefillS = (uint16_t)intField(L, 1, "advert_refill_s", 1, 65535, n.advertRefillS);
        n.srcBurst = (uint8_t)intField(L, 1, "src_burst", 0, 255, n.srcBurst);
        n.srcPerMin = (uint8_t)intField(L, 1, "src_per_min", 1, 255, n.srcPerMin);
        c = n;
    }
    lua_newtable(L);
    lua_pushstring(L, kModes[(int)c.mode]); lua_setfield(L, -2, "mode");
    lua_pushstring(L, kChan[(int)c.chan]); lua_setfield(L, -2, "chan");
    lua_pushboolean(L, c.dropMalformed); lua_setfield(L, -2, "malformed");
    lua_pushinteger(L, c.advertBurst); lua_setfield(L, -2, "advert_burst");
    lua_pushinteger(L, c.advertRefillS); lua_setfield(L, -2, "advert_refill_s");
    lua_pushinteger(L, c.srcBurst); lua_setfield(L, -2, "src_burst");
    lua_pushinteger(L, c.srcPerMin); lua_setfield(L, -2, "src_per_min");
    return 1;
}

// @lua ez.mesh.spam_stats(reset?) -> table
// @brief Relay spam filter counters since boot (or the last reset)
// @param reset When true, zero the counters after reading
// @return { checked, malformed, blocked, not_allowed, advert_rate, source_rate, name, dropped, allowed, blocked_entries, trusted }
LUA_FUNCTION(l_mesh_spam_stats) {
    spam::Filter& f = spam::instance();
    const spam::Counters& c = f.counters();
    lua_newtable(L);
    lua_pushinteger(L, c.checked); lua_setfield(L, -2, "checked");
    uint32_t total = 0;
    for (size_t i = 1; i < (size_t)spam::Verdict::Count; i++) {
        lua_pushinteger(L, c.dropped[i]);
        lua_setfield(L, -2, spam::verdictName((spam::Verdict)i));
        total += c.dropped[i];
    }
    lua_pushinteger(L, total); lua_setfield(L, -2, "dropped");
    lua_pushinteger(L, (lua_Integer)f.count(true)); lua_setfield(L, -2, "allowed");
    lua_pushinteger(L, (lua_Integer)f.count(false)); lua_setfield(L, -2, "blocked_entries");
    lua_pushinteger(L, (lua_Integer)f.trustedCount()); lua_setfield(L, -2, "trusted");
    if (lua_toboolean(L, 1)) f.resetCounters();
    return 1;
}

// @lua ez.mesh.spam_add(key_hex, kind, hours?) -> boolean, string|nil
// @brief Put a node on the block or allow list
// @description key_hex is a 64-digit pubkey or a 1..3-byte path hash
// (2..6 hex digits). Re-adding a key replaces its entry. A timed entry
// needs the clock set. The list holds 32 entries.
// @param key_hex Pubkey or path hash in hex
// @param kind "block" or "allow"
// @param hours Hours until the entry expires; 0 or nil = permanent
// @return true, or false and an error message
LUA_FUNCTION(l_mesh_spam_add) {
    uint8_t key[32];
    size_t len = 0;
    if (!parseKey(luaL_checkstring(L, 1), key, len)) {
        lua_pushboolean(L, 0);
        lua_pushstring(L, "key must be 64 hex digits or a 1-3 byte hash");
        return 2;
    }
    static const char* const kinds[] = {"block", "allow", nullptr};
    bool allow = luaL_checkoption(L, 2, nullptr, kinds) == 1;
    lua_Integer hours = luaL_optinteger(L, 3, 0);
    if (hours < 0 || hours > 24 * 365) return luaL_error(L, "hours must be 0..8760");
    uint32_t now = unixNow();
    if (hours && !now) {
        lua_pushboolean(L, 0);
        lua_pushstring(L, "clock not set");
        return 2;
    }
    if (!spam::instance().add(key, len, allow, (uint32_t)hours, now)) {
        lua_pushboolean(L, 0);
        lua_pushstring(L, "list full");
        return 2;
    }
    lua_pushboolean(L, 1);
    return 1;
}

// @lua ez.mesh.spam_remove(key_hex) -> boolean
// @brief Remove a key from the block or allow list
// @param key_hex Same key as given to spam_add
// @return true when an entry was removed
LUA_FUNCTION(l_mesh_spam_remove) {
    uint8_t key[32];
    size_t len = 0;
    lua_pushboolean(L, parseKey(luaL_checkstring(L, 1), key, len) && spam::instance().remove(key, len));
    return 1;
}

// @lua ez.mesh.spam_clear(kind) -> nil
// @brief Empty the block or the allow list
// @param kind "block" or "allow"
LUA_FUNCTION(l_mesh_spam_clear) {
    static const char* const kinds[] = {"block", "allow", nullptr};
    spam::instance().clear(luaL_checkoption(L, 1, nullptr, kinds) == 1);
    return 0;
}

// @lua ez.mesh.spam_list() -> table
// @brief Block and allow list entries, expired ones dropped first
// @return Array of { key = hex, kind = "block"|"allow", expires = unix seconds or 0 }
LUA_FUNCTION(l_mesh_spam_list) {
    spam::Filter& f = spam::instance();
    f.expire(unixNow());
    lua_createtable(L, (int)f.count(), 0);
    for (size_t i = 0; i < f.count(); i++) {
        const spam::Entry& e = f.at(i);
        lua_newtable(L);
        pushHex(L, e.key, e.keyLen); lua_setfield(L, -2, "key");
        lua_pushstring(L, e.allow ? "allow" : "block"); lua_setfield(L, -2, "kind");
        lua_pushinteger(L, (lua_Integer)e.expires); lua_setfield(L, -2, "expires");
        lua_rawseti(L, -2, (lua_Integer)i + 1);
    }
    return 1;
}

// @lua ez.mesh.spam_set_trusted(keys) -> integer
// @brief Replace the trusted set (contacts): always relayed in allow mode, never blocked by hash
// @description Only the first byte of each key is used, because that is all
// a DM header or path carries. Pass every contact except ones the user
// blocked. Not persisted; set again at boot and on contact changes.
// @param keys Array of pubkey hex strings (at least 2 digits each)
// @return Number of distinct hashes now trusted
LUA_FUNCTION(l_mesh_spam_set_trusted) {
    luaL_checktype(L, 1, LUA_TTABLE);
    uint8_t bm[32] = {};
    lua_Integer n = (lua_Integer)lua_rawlen(L, 1);
    for (lua_Integer i = 1; i <= n; i++) {
        lua_rawgeti(L, 1, i);
        const char* s = lua_tostring(L, -1);
        uint8_t b[32];
        size_t len = 0;
        if (s && strlen(s) >= 2) {
            char two[3] = {s[0], s[1], 0};
            if (parseKey(two, b, len)) bm[b[0] >> 3] |= (uint8_t)(1u << (b[0] & 7));
        }
        lua_pop(L, 1);
    }
    spam::instance().setTrusted(bm);
    lua_pushinteger(L, (lua_Integer)spam::instance().trustedCount());
    return 1;
}

// @lua ez.mesh.spam_export() -> string
// @brief Settings and lists as a binary blob for storage (format in spam_filter.h)
// @return Binary string
LUA_FUNCTION(l_mesh_spam_export) {
    uint8_t buf[spam::Filter::kMaxBlob];
    size_t n = spam::instance().serialize(buf, sizeof(buf));
    lua_pushlstring(L, (const char*)buf, n);
    return 1;
}

// @lua ez.mesh.spam_import(blob) -> boolean
// @brief Load settings and lists saved by spam_export
// @description A damaged or unknown blob is refused and changes nothing.
// @param blob String from spam_export
// @return true when loaded
LUA_FUNCTION(l_mesh_spam_import) {
    size_t len = 0;
    const char* s = luaL_checklstring(L, 1, &len);
    lua_pushboolean(L, spam::instance().deserialize((const uint8_t*)s, len));
    return 1;
}

namespace {
const char* const kRuleKinds[] = {"name", "text", nullptr};

spam::RuleList& ruleList(lua_State* L, int idx) {
    int k = luaL_checkoption(L, idx, nullptr, kRuleKinds);
    return k == 0 ? spam::instance().names() : spam::instance().texts();
}
}  // namespace

// @lua ez.mesh.spam_rules(kind) -> table
// @brief Channel message rules of one kind, in list order
// @description kind "name": "Name" matches a channel sender named exactly
// that, "Prefix#" matches Prefix followed by one or more digits (case and
// surrounding spaces ignored). kind "text": a phrase matched anywhere in
// the message body after folding (ASCII case, accents and emoji ignored);
// "*" matches any run of characters, a phrase in double quotes matches
// whole words only. While any rule exists, the repeater does not relay
// matching channel messages it can decrypt (see spam_set_chan_keys), in
// every filter mode. DMs are never matched.
// @param kind "name" or "text"
// @return Array of rule strings
// @end
LUA_FUNCTION(l_mesh_spam_rules) {
    const spam::RuleList& r = ruleList(L, 1);
    lua_createtable(L, (int)r.count(), 0);
    for (size_t i = 0; i < r.count(); i++) {
        lua_pushstring(L, r.at(i));
        lua_rawseti(L, -2, (int)i + 1);
    }
    return 1;
}

// @lua ez.mesh.spam_rule_add(kind, rule) -> boolean, string|nil
// @brief Add a channel name or text rule (not saved; persist with spam_export)
// @description Name rules: 1..24 printable ASCII, no leading or trailing
// space, a final # means "followed by digits". Text rules: 1..32 printable
// ASCII, no leading or trailing space, at least two characters other than
// * and space, at most two *, quotes only around the whole phrase.
// At most 32 rules of each kind; re-adding a rule (any case) keeps one.
// @param kind "name" or "text"
// @param rule Rule string
// @return true, or false and "invalid rule" / "list full"
// @end
LUA_FUNCTION(l_mesh_spam_rule_add) {
    spam::RuleList& r = ruleList(L, 1);
    size_t len;
    const char* s = luaL_checklstring(L, 2, &len);
    if (!r.valid(s, len)) {
        lua_pushboolean(L, 0);
        lua_pushstring(L, "invalid rule");
        return 2;
    }
    if (!r.add(s, len)) {
        lua_pushboolean(L, 0);
        lua_pushstring(L, "list full");
        return 2;
    }
    lua_pushboolean(L, 1);
    return 1;
}

// @lua ez.mesh.spam_rule_remove(kind, rule) -> boolean
// @brief Remove a channel name or text rule (case ignored)
// @param kind "name" or "text"
// @param rule Rule as listed by spam_rules
// @return true when a rule was removed
// @end
LUA_FUNCTION(l_mesh_spam_rule_remove) {
    spam::RuleList& r = ruleList(L, 1);
    size_t len;
    const char* s = luaL_checklstring(L, 2, &len);
    lua_pushboolean(L, r.remove(s, len));
    return 1;
}

// @lua ez.mesh.spam_chan_match(sender, body) -> string|nil, string|nil
// @brief The first channel rule matching a channel message
// @param sender Sender name as found before ": " (nil or "" to skip name rules)
// @param body Message text after ": " (nil to skip text rules)
// @return The matching rule and its kind ("name" / "text"), or nil
// @end
LUA_FUNCTION(l_mesh_spam_chan_match) {
    size_t nl = 0, bl = 0;
    const char* n = luaL_optlstring(L, 1, "", &nl);
    const char* b = luaL_optlstring(L, 2, nullptr, &bl);
    const spam::Filter& f = spam::instance();
    int i = nl ? f.names().match(n, nl) : -1;
    if (i >= 0) {
        lua_pushstring(L, f.names().at((size_t)i));
        lua_pushliteral(L, "name");
        return 2;
    }
    i = b ? f.texts().match(b, bl) : -1;
    if (i >= 0) {
        lua_pushstring(L, f.texts().at((size_t)i));
        lua_pushliteral(L, "text");
        return 2;
    }
    lua_pushnil(L);
    return 1;
}

// @lua ez.mesh.spam_set_chan_keys(channels) -> integer
// @brief Channel keys the relay may use to read sender names
// @description Replaces the set. Only used to apply channel name
// and text rules to channel messages this node repeats. At most 16 keys
// are kept.
// @param channels Array of { hash = integer, key = 16-byte string }
// @return Number of keys stored
// @end
LUA_FUNCTION(l_mesh_spam_set_chan_keys) {
    luaL_checktype(L, 1, LUA_TTABLE);
    spam::ChanKey keys[spam::kMaxChanKeys];
    size_t n = 0;
    lua_Integer len = (lua_Integer)lua_rawlen(L, 1);
    for (lua_Integer i = 1; i <= len && n < spam::kMaxChanKeys; i++) {
        lua_rawgeti(L, 1, i);
        if (lua_istable(L, -1)) {
            lua_getfield(L, -1, "hash");
            lua_getfield(L, -2, "key");
            size_t kl = 0;
            const char* k = lua_isstring(L, -1) ? lua_tolstring(L, -1, &kl) : nullptr;
            if (lua_isinteger(L, -2) && k && kl == 16) {
                keys[n].hash = (uint8_t)lua_tointeger(L, -2);
                memcpy(keys[n].key, k, 16);
                n++;
            }
            lua_pop(L, 2);
        }
        lua_pop(L, 1);
    }
    spam::instance().setChanKeys(keys, n);
    lua_pushinteger(L, (lua_Integer)n);
    return 1;
}

static const luaL_Reg spam_funcs[] = {
    {"spam_rules",         l_mesh_spam_rules},
    {"spam_rule_add",      l_mesh_spam_rule_add},
    {"spam_rule_remove",   l_mesh_spam_rule_remove},
    {"spam_chan_match",    l_mesh_spam_chan_match},
    {"spam_set_chan_keys", l_mesh_spam_set_chan_keys},
    {"spam_config",      l_mesh_spam_config},
    {"spam_stats",       l_mesh_spam_stats},
    {"spam_add",         l_mesh_spam_add},
    {"spam_remove",      l_mesh_spam_remove},
    {"spam_clear",       l_mesh_spam_clear},
    {"spam_list",        l_mesh_spam_list},
    {"spam_set_trusted", l_mesh_spam_set_trusted},
    {"spam_export",      l_mesh_spam_export},
    {"spam_import",      l_mesh_spam_import},
    {nullptr, nullptr}
};

void registerSpamFunctions(lua_State* L) {
    lua_getglobal(L, "ez");
    lua_getfield(L, -1, "mesh");
    luaL_setfuncs(L, spam_funcs, 0);
    lua_pop(L, 2);
}
