#pragma once

#include <cstdint>

struct lua_State;

// Lua timers (ez.system.set_timer / set_interval / cancel_timer) and the
// global defer(). Kept apart from system_bindings.cpp and free of hardware
// headers so tools/tests/bindings can run this code on the host.

// Adds set_timer, set_interval and cancel_timer to the existing ez.system
// table and registers the global defer(). Call after ez.system exists.
void registerTimerFunctions(lua_State* L);

// Fires every due timer, then resumes the coroutines parked by defer().
// Called from LuaRuntime::update() once per loop() pass.
void processLuaTimers();

// Milliseconds until the earliest active Lua timer fires (0 if one is
// already due, UINT32_MAX if none). Deferred coroutines count as due.
// Used by loop() to bound its idle wait.
uint32_t luaTimersMsUntilDue();
