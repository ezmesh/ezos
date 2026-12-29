#pragma once

extern "C" {
#include <lua.h>
}

namespace remote_bindings {
void registerBindings(lua_State* L);
}
