#pragma once

struct lua_State;

// ez.storage preference functions (get_pref, set_pref, remove_pref,
// clear_prefs, list_prefs) on the NVS namespace "lua_storage". Kept apart
// from storage_bindings.cpp, which needs the SD and LittleFS drivers, so
// tools/tests/bindings can run this code on the host against a fake NVS.

// Adds the preference functions to the existing ez.storage table.
void registerPrefsFunctions(lua_State* L);
