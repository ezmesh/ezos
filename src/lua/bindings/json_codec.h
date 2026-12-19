#pragma once

extern "C" {
#include <lua.h>
}

// Lua C functions implementing ez.storage.json_encode / json_decode.
int luaJsonEncode(lua_State* L);
int luaJsonDecode(lua_State* L);
