#include "lua_protect.h"

namespace lua_protect {

namespace {

struct Job {
    Builder build;
    void* ud;
};

int trampoline(lua_State* L) {
    Job* job = static_cast<Job*>(lua_touserdata(L, 1));
    lua_settop(L, 0);
    job->build(L, job->ud);
    return lua_gettop(L);
}

void pushOomPair(lua_State* L, void*) {
    lua_pushnil(L);
    lua_pushliteral(L, "out of memory");
}

}  // namespace

int call(lua_State* L, Builder build, void* ud, int nresults) {
    Job job{build, ud};
    // A light C function and a light userdata are plain values: pushing
    // them allocates nothing, so this setup cannot itself raise an error.
    // The two slots are within the LUA_MINSTACK headroom every C entry has.
    lua_pushcfunction(L, trampoline);
    lua_pushlightuserdata(L, &job);
    return lua_pcall(L, 1, nresults, 0);
}

bool moveTo(lua_State* from, lua_State* co, int n) {
    if (!lua_checkstack(co, n)) return false;
    lua_xmove(from, co, n);
    return true;
}

int pushOutOfMemory(lua_State* main, lua_State* co) {
    // "out of memory" is normally already interned (Lua keeps the text of
    // its own memory error), but building it can still fail; do it under
    // pcall on the main state and move it across.
    if (call(main, pushOomPair, nullptr, 2) != LUA_OK) {
        lua_pop(main, 1);
        return 0;
    }
    if (!moveTo(main, co, 2)) {
        lua_pop(main, 2);
        return 0;
    }
    return 2;
}

}  // namespace lua_protect
