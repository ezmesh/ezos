#pragma once

struct lua_State;

// ez.mesh.spam_* : configuration, block / allow list and counters of the
// relay spam filter (src/mesh/spam_filter.h). Pure, so
// tools/tests/bindings runs it on the host.
void registerSpamFunctions(lua_State* L);
