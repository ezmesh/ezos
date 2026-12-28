// ez.storage preferences
// Typed key-value settings in the NVS namespace "lua_storage". Depends only
// on Preferences and the NVS iterator, so tools/tests/bindings builds this
// file on the host.

#include "prefs_bindings.h"
#include "../lua_bindings.h"
#include <Arduino.h>
#include <Preferences.h>
#include <nvs.h>

static Preferences prefs;
static bool prefsOpened = false;

// Counts calls that may have changed a preference (set_pref, remove_pref,
// clear_prefs), successful or not. Lua code that polls a setting compares
// this with the value it saw last and re-reads NVS only when it moved; an
// NVS lookup takes milliseconds at the idle CPU clock. This binding is the
// only writer of the namespace at run time (C++ opens it read-only).
static uint32_t prefWrites = 0;

// Ensure preferences are open
static void ensurePrefs() {
    if (!prefsOpened) {
        prefs.begin("lua_storage", false);
        prefsOpened = true;
    }
}

// @lua ez.storage.get_pref(key, default) -> string|integer|number|boolean
// @brief Get preference value
// @description Retrieves a stored preference value from non-volatile storage (NVS).
// Preferences persist across reboots and are faster to access than files. Use for
// settings, calibration values, and other small key-value data. The value comes
// back with the type set_pref stored: strings as strings, integers as integers,
// floats as floats (single precision) and booleans as booleans. Integer settings
// seeded by the web flasher (int8 0/1) read back as integers.
// @param key Preference key (max 15 chars)
// @param default Default value if key not found (optional)
// @return Stored value, or default/nil if not found
// @example
// local brightness = ez.storage.get_pref("brightness", "200")
// local volume = ez.storage.get_pref("volume", "80")
// @end
LUA_FUNCTION(l_storage_get_pref) {
    LUA_CHECK_ARGC_RANGE(L, 1, 2);
    const char* key = luaL_checkstring(L, 1);

    ensurePrefs();

    // One lookup tells both whether the key exists and how to read it
    // (isKey() is getType() != PT_INVALID, so calling both searched NVS
    // twice).
    PreferenceType type = prefs.getType(key);
    if (type == PT_INVALID) {
        if (lua_gettop(L) >= 2) {
            lua_pushvalue(L, 2);  // Return default
        } else {
            lua_pushnil(L);
        }
        return 1;
    }

    // Get the type of the stored preference and read accordingly.
    // Picking the right getter matters: each NVS type has its own call
    // (e.g. getInt only reads PT_I32), and calling the wrong one
    // silently returns the default.
    //
    // Type rules (they also cover entries written by older firmware,
    // since set_pref has always stored the same NVS types):
    // - PT_U8 is a boolean. set_pref(key, true/false) stores it through
    //   Preferences.putBool, which writes a uint8, and nothing else
    //   writes uint8 into this namespace (the web flasher seeds int8 for
    //   its 0/1 settings). Older firmware returned 1/0 here.
    // - PT_BLOB of exactly 4 bytes is a float from set_pref(key, 1.5)
    //   (Preferences.putFloat). Older firmware returned "" here.
    // - Other integer types read as integers, including int8 0/1.
    switch (type) {
        case PT_I8:
            lua_pushinteger(L, prefs.getChar(key, 0));
            break;
        case PT_U8:
            lua_pushboolean(L, prefs.getUChar(key, 0) != 0);
            break;
        case PT_I16:
            lua_pushinteger(L, prefs.getShort(key, 0));
            break;
        case PT_U16:
            lua_pushinteger(L, prefs.getUShort(key, 0));
            break;
        case PT_I32:
            lua_pushinteger(L, prefs.getInt(key, 0));
            break;
        case PT_U32:
            lua_pushinteger(L, prefs.getUInt(key, 0));
            break;
        case PT_I64:
            lua_pushinteger(L, (lua_Integer)prefs.getLong64(key, 0));
            break;
        case PT_U64:
            lua_pushinteger(L, (lua_Integer)prefs.getULong64(key, 0));
            break;
        case PT_STR:
            lua_pushstring(L, prefs.getString(key, "").c_str());
            break;
        case PT_BLOB:
            if (prefs.getBytesLength(key) == sizeof(float)) {
                lua_pushnumber(L, prefs.getFloat(key, 0.0f));
            } else {
                // Not written by set_pref; no Lua shape for it.
                lua_pushstring(L, "");
            }
            break;
        default:
            // Unknown type — fall back to bool read and push as bool.
            lua_pushboolean(L, prefs.getBool(key, false));
            break;
    }
    return 1;
}

// @lua ez.storage.set_pref(key, value) -> boolean
// @brief Set preference value
// @description Stores a value in non-volatile storage (NVS). Values persist across
// reboots. Supports strings, integers, floats, and booleans. The key length is
// limited to 15 characters.
// @param key Preference key (max 15 chars)
// Passing nil deletes the key, same as remove_pref().
// @param value Value to store (string, number, or boolean); nil deletes the key
// @return true if saved successfully (including an empty string), or if nil removed the key
// @example
// ez.storage.set_pref("brightness", 200)
// ez.storage.set_pref("username", "Alice")
// ez.storage.set_pref("gps_enabled", true)
// @end
LUA_FUNCTION(l_storage_set_pref) {
    LUA_CHECK_ARGC(L, 2);
    const char* key = luaL_checkstring(L, 1);

    // NVS caps key names at 15 chars (NVS_KEY_NAME_MAX_SIZE - 1).
    // Anything longer is rejected by nvs_set_*, but Arduino's
    // Preferences library swallows the error and returns 0, so the
    // setter looks like it worked while the value silently drops on
    // the floor. We've been bitten by this twice (ui_sounds_enabled,
    // display_brightness); fail loud here instead.
    if (strlen(key) > 15) {
        Serial.printf("[Storage] set_pref(\"%s\"): key too long for NVS "
                      "(%u chars, max 15) -- value will not persist\n",
                      key, (unsigned)strlen(key));
        lua_pushboolean(L, false);
        return 1;
    }

    ensurePrefs();
    prefWrites++;

    bool ok = false;
    // Dispatch on the value's actual Lua type, not on the convertible-to
    // type: lua_isnumber("1") and lua_isstring(1) are both true, which
    // used to route a string "1" into putFloat() — stored as a blob,
    // then read back as an empty string. Using lua_type pins us to what
    // the caller actually passed.
    int t = lua_type(L, 2);
    if (t == LUA_TBOOLEAN) {
        ok = prefs.putBool(key, lua_toboolean(L, 2)) > 0;
    } else if (t == LUA_TNUMBER) {
        if (lua_isinteger(L, 2)) {
            ok = prefs.putInt(key, lua_tointeger(L, 2)) > 0;
        } else {
            ok = prefs.putFloat(key, lua_tonumber(L, 2)) > 0;
        }
    } else if (t == LUA_TSTRING) {
        const char* str = lua_tostring(L, 2);
        ok = prefs.putString(key, str) > 0;
        if (!ok && str[0] == '\0') {
            // putString returns the string length, so "" reports 0 even
            // when it was written. Confirm by reading the entry back.
            ok = prefs.getType(key) == PT_STR && prefs.getString(key, "x").length() == 0;
        }
    } else if (t == LUA_TNIL) {
        // nil means "unset": delete the key so get_pref returns its default.
        // remove() reports false for an absent key, so check the result.
        prefs.remove(key);
        ok = !prefs.isKey(key);
    } else {
        // Tables / userdata -- coerce to a string representation.
        ok = prefs.putString(key, luaL_tolstring(L, 2, nullptr)) > 0;
        lua_pop(L, 1);
    }

    lua_pushboolean(L, ok);
    return 1;
}

// @lua ez.storage.remove_pref(key) -> boolean
// @brief Remove a preference
// @description Deletes a single preference from non-volatile storage. Use
// clear_prefs() to remove all preferences at once.
// @param key Preference key to remove
// @return true if preference was removed
// @example
// ez.storage.remove_pref("old_setting")
// @end
LUA_FUNCTION(l_storage_remove_pref) {
    LUA_CHECK_ARGC(L, 1);
    const char* key = luaL_checkstring(L, 1);

    ensurePrefs();
    prefWrites++;
    lua_pushboolean(L, prefs.remove(key));
    return 1;
}

// @lua ez.storage.clear_prefs() -> boolean
// @brief Clear all preferences
// @description Removes all stored preferences from non-volatile storage. Use with
// caution - this resets all settings to defaults. Useful for factory reset
// functionality.
// @return true if all preferences were cleared
// @example
// -- Factory reset
// ez.storage.clear_prefs()
// print("All settings reset to defaults")
// @end
LUA_FUNCTION(l_storage_clear_prefs) {
    ensurePrefs();
    prefWrites++;
    lua_pushboolean(L, prefs.clear());
    return 1;
}

// @lua ez.storage.pref_writes() -> integer
// @brief Count of preference writes since boot
// @description Goes up by one on every set_pref, remove_pref and clear_prefs
// call. Code that needs a setting on every loop pass keeps its own copy and
// reads NVS again only when this number has changed, instead of calling
// get_pref each time (a lookup takes milliseconds at the idle CPU clock).
// Only compare for equality; the counter wraps.
// @return Number of write calls since boot
// @example
// local seen, timeout
// local function ss_timeout()
//     local n = ez.storage.pref_writes()
//     if n ~= seen then
//         seen = n
//         timeout = tonumber(ez.storage.get_pref("ss_timeout", 0)) or 0
//     end
//     return timeout
// end
// @end
LUA_FUNCTION(l_storage_pref_writes) {
    // Kept inside the positive lua_Integer range (32-bit on the device).
    lua_pushinteger(L, (lua_Integer)(prefWrites & 0x7FFFFFFF));
    return 1;
}

// @lua ez.storage.list_prefs() -> table
// @brief Enumerate every pref in the lua_storage namespace
// @description Returns an array of { key = "...", type = "bool" | "int" |
// "string" | "float" | "blob" } for every key currently stored in NVS
// under the Lua prefs namespace. Used by the developer prefs editor
// to show all keys — including ones not declared in the system-prefs
// registry.
// @return Array of {key, type} tables
// @end
LUA_FUNCTION(l_storage_list_prefs) {
    ensurePrefs();
    lua_newtable(L);
    int index = 0;

    // The ESP32 Preferences library opens NVS in the "nvs" partition
    // and its own namespace (here "lua_storage"). ESP-IDF 5 returns the
    // iterator through an out-param and nvs_entry_next() advances it in
    // place; it must be released even after a partial walk.
    nvs_iterator_t it = nullptr;
    esp_err_t res = nvs_entry_find("nvs", "lua_storage", NVS_TYPE_ANY, &it);
    while (res == ESP_OK && it != nullptr) {
        nvs_entry_info_t info;
        nvs_entry_info(it, &info);

        // Report the exact NVS storage type so the editor can pick a
        // matching setter and display accurate metadata. Booleans are
        // stored as uint8 by Preferences.putBool — the editor treats
        // int8/uint8 as bool-ish (0/non-zero) when it makes sense, but
        // the type label itself stays honest about what's on disk.
        const char* typeStr = "unknown";
        switch (info.type) {
            case NVS_TYPE_I8:     typeStr = "int8";   break;
            case NVS_TYPE_U8:     typeStr = "uint8";  break;
            case NVS_TYPE_I16:    typeStr = "int16";  break;
            case NVS_TYPE_U16:    typeStr = "uint16"; break;
            case NVS_TYPE_I32:    typeStr = "int32";  break;
            case NVS_TYPE_U32:    typeStr = "uint32"; break;
            case NVS_TYPE_I64:    typeStr = "int64";  break;
            case NVS_TYPE_U64:    typeStr = "uint64"; break;
            case NVS_TYPE_STR:    typeStr = "string"; break;
            case NVS_TYPE_BLOB:   typeStr = "blob";   break;
            default:              typeStr = "unknown"; break;
        }

        lua_newtable(L);
        lua_pushstring(L, info.key);
        lua_setfield(L, -2, "key");
        lua_pushstring(L, typeStr);
        lua_setfield(L, -2, "type");
        lua_rawseti(L, -2, ++index);

        res = nvs_entry_next(&it);
    }
    nvs_release_iterator(it);  // Safe on NULL
    return 1;
}

static const luaL_Reg prefs_funcs[] = {
    {"get_pref",          l_storage_get_pref},
    {"set_pref",          l_storage_set_pref},
    {"remove_pref",       l_storage_remove_pref},
    {"clear_prefs",       l_storage_clear_prefs},
    {"pref_writes",       l_storage_pref_writes},
    {"list_prefs",        l_storage_list_prefs},
    {nullptr, nullptr}
};

void registerPrefsFunctions(lua_State* L) {
    lua_getglobal(L, "ez");
    lua_getfield(L, -1, "storage");
    luaL_setfuncs(L, prefs_funcs, 0);
    lua_pop(L, 2);
}
