#pragma once

// JSON rendering of Lua values for the remote-control LUA_EXEC reply.
//
// Kept free of Arduino and hardware headers so the host binding tests
// (tools/tests/bindings) and the Lua fuzzer (tools/fuzz) can build it.

#include <cstddef>

extern "C" {
#include <lua.h>
}

namespace remote_json {

// Writes the `count` stack values starting at `first` into buf as JSON: a
// single value as itself, several as a JSON array. Never writes more than
// `cap` bytes and never NUL-terminates. Output that does not fit is cut at
// an element boundary (or inside a string), so the result is always
// well-formed JSON. Tables nest at most 6 levels; deeper ones become
// "<nested>". Returns the number of bytes written.
size_t serialize(lua_State* L, int first, int count, char* buf, size_t cap);

}  // namespace remote_json
