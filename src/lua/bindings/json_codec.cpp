// Lua <-> JSON conversion behind ez.storage.json_encode / json_decode.
// Kept free of filesystem and hardware dependencies so the host fuzz harness
// (tools/fuzz) can compile it against the real Lua VM.

#include "json_codec.h"
#include "../lua_bindings.h"
#include <ArduinoJson.h>
#include <string>

// Deepest table nesting that is encoded. Matches ArduinoJson's default
// deserialisation nesting limit, so anything we emit can be read back.
// Deeper values (including self-referencing tables, which would otherwise
// recurse until the Lua stack or the C stack overflows) become null.
static constexpr int kMaxJsonDepth = 10;

// Helper: Convert Lua value to JSON
static void luaToJson(lua_State* L, int idx, JsonVariant json, int depth);
static void luaTableToJson(lua_State* L, int idx, JsonVariant json, int depth) {
    // lua_next and the recursive calls each need a few free stack slots.
    if (!lua_checkstack(L, 8)) {
        json.set(nullptr);
        return;
    }
    // Check if array or object by looking at keys
    bool isArray = true;
    lua_Integer maxIdx = 0;
    lua_Integer entries = 0;

    lua_pushnil(L);
    while (lua_next(L, idx) != 0) {
        if (lua_type(L, -2) != LUA_TNUMBER || !lua_isinteger(L, -2)) {
            isArray = false;
            lua_pop(L, 2);
            break;
        }
        lua_Integer i = lua_tointeger(L, -2);
        if (i > maxIdx) maxIdx = i;
        entries++;
        lua_pop(L, 1);
    }

    // A table like {[2000000000] = 1} would otherwise be expanded into a
    // two-billion-element array of nulls. Tables with only small holes still
    // encode as arrays; sparser ones fall back to an object.
    if (isArray && maxIdx > 4 * entries + 16) isArray = false;

    if (isArray && maxIdx > 0) {
        JsonArray arr = json.to<JsonArray>();
        for (lua_Integer i = 1; i <= maxIdx; i++) {
            lua_rawgeti(L, idx, i);
            JsonVariant elem = arr.add<JsonVariant>();
            luaToJson(L, lua_gettop(L), elem, depth + 1);
            lua_pop(L, 1);
        }
    } else {
        JsonObject obj = json.to<JsonObject>();
        lua_pushnil(L);
        while (lua_next(L, idx) != 0) {
            // lua_tostring converts a number key in place, which would confuse
            // lua_next, so convert a copy of the key instead. The copy is
            // owned by std::string because the Lua string it points into may
            // be collected before the document is serialised.
            lua_pushvalue(L, -2);
            const char* key = lua_tostring(L, -1);
            std::string keyCopy = key ? key : "";
            lua_pop(L, 1);
            if (key) {
                JsonVariant val = obj[keyCopy].to<JsonVariant>();
                luaToJson(L, lua_gettop(L), val, depth + 1);
            }
            lua_pop(L, 1);
        }
    }
}

static void luaToJson(lua_State* L, int idx, JsonVariant json, int depth) {
    int absIdx = lua_absindex(L, idx);
    switch (lua_type(L, absIdx)) {
        case LUA_TNIL:
            json.set(nullptr);
            break;
        case LUA_TBOOLEAN:
            json.set(lua_toboolean(L, absIdx) != 0);
            break;
        case LUA_TNUMBER:
            if (lua_isinteger(L, absIdx)) {
                json.set(lua_tointeger(L, absIdx));
            } else {
                json.set(lua_tonumber(L, absIdx));
            }
            break;
        case LUA_TSTRING:
            json.set(lua_tostring(L, absIdx));
            break;
        case LUA_TTABLE:
            if (depth >= kMaxJsonDepth) {
                json.set(nullptr);
            } else {
                luaTableToJson(L, absIdx, json, depth);
            }
            break;
        default:
            json.set(nullptr);
            break;
    }
}

// Helper: Convert JSON to Lua value
static void jsonToLua(lua_State* L, JsonVariantConst json) {
    if (json.isNull()) {
        lua_pushnil(L);
    } else if (json.is<bool>()) {
        lua_pushboolean(L, json.as<bool>());
    } else if (json.is<long long>()) {
        // lua_Integer is 32-bit (LUA_32BITS). Values outside that range
        // become floats: they lose precision instead of wrapping around.
        long long v = json.as<long long>();
        if (v >= (long long)LUA_MININTEGER && v <= (long long)LUA_MAXINTEGER) {
            lua_pushinteger(L, (lua_Integer)v);
        } else {
            lua_pushnumber(L, (lua_Number)v);
        }
    } else if (json.is<double>()) {
        lua_pushnumber(L, json.as<double>());
    } else if (json.is<const char*>()) {
        lua_pushstring(L, json.as<const char*>());
    } else if (json.is<JsonArrayConst>()) {
        JsonArrayConst arr = json.as<JsonArrayConst>();
        lua_createtable(L, arr.size(), 0);
        int i = 1;
        for (JsonVariantConst elem : arr) {
            jsonToLua(L, elem);
            lua_rawseti(L, -2, i++);
        }
    } else if (json.is<JsonObjectConst>()) {
        JsonObjectConst obj = json.as<JsonObjectConst>();
        lua_createtable(L, 0, obj.size());
        for (JsonPairConst kv : obj) {
            jsonToLua(L, kv.value());
            lua_setfield(L, -2, kv.key().c_str());
        }
    } else {
        lua_pushnil(L);
    }
}

int luaJsonEncode(lua_State* L) {
    LUA_CHECK_ARGC(L, 1);

    JsonDocument doc;
    JsonVariant root = doc.to<JsonVariant>();
    luaToJson(L, 1, root, 0);

    std::string output;
    serializeJson(doc, output);
    lua_pushstring(L, output.c_str());
    return 1;
}

int luaJsonDecode(lua_State* L) {
    LUA_CHECK_ARGC(L, 1);
    const char* json = luaL_checkstring(L, 1);

    JsonDocument doc;
    DeserializationError err = deserializeJson(doc, json);

    if (err) {
        lua_pushnil(L);
        lua_pushstring(L, err.c_str());
        return 2;
    }

    jsonToLua(L, doc.as<JsonVariantConst>());
    return 1;
}

