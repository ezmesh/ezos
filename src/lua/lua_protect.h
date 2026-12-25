#pragma once

// Protected stack building for C++ -> Lua handoffs.
//
// Code that runs outside any Lua call (the main loop, bus delivery, async
// result delivery, radio callbacks) has no error handler above it. If a
// lua_push* or lua_newtable there fails to allocate, Lua raises a memory
// error, finds no handler and calls the panic function, which aborts the
// firmware. A 400 KB file read arriving while the heap is nearly full is
// enough to do that (issue #564).
//
// lua_protect::call() runs a builder function inside lua_pcall, so any
// error it raises (out of memory, or an error from a Lua callback the
// builder calls with lua_call) comes back as a status code instead.

extern "C" {
#include <lua.h>
}

namespace lua_protect {

using Builder = void (*)(lua_State* L, void* ud);

// Runs build(L, ud) under lua_pcall on L, which must be a thread that is
// not suspended (use the main state, not a yielded coroutine). The builder
// starts with an empty stack, may push values and may lua_call Lua
// functions. On LUA_OK the first `nresults` values it left are on L's
// stack (padded with nil). On any other status the error value is on top
// of L's stack; the caller logs and pops it.
int call(lua_State* L, Builder build, void* ud, int nresults);

// call() for any callable taking (lua_State*). The callable should not own
// objects with destructors in its body: a Lua error unwinds with longjmp
// and skips them.
template <typename F>
int call(lua_State* L, F& fn, int nresults) {
    return call(L, [](lua_State* S, void* ud) { (*static_cast<F*>(ud))(S); }, &fn, nresults);
}

// Moves the top `n` values of `from` onto the suspended coroutine `co`.
// Returns false, leaving both stacks unchanged, when co's stack cannot
// grow by n slots.
bool moveTo(lua_State* from, lua_State* co, int n);

// Pushes `nil, "out of memory"` onto the suspended coroutine `co`: what a
// coroutine waiting for a result receives when the result could not be
// handed over. Returns the number of values pushed (0 if even that fails,
// in which case the coroutine is resumed with no values, i.e. nil).
int pushOutOfMemory(lua_State* main, lua_State* co);

}  // namespace lua_protect
