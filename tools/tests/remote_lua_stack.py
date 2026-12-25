"""Stack balance of remote_json::serialize (src/remote/lua_result_json.cpp)
in the real Lua VM.

Run: python3 tools/tests/remote_lua_stack.py /path/to/Esp32Lua/src/lua"""
import pathlib
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parents[2]
lua = pathlib.Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as tmp:
    tmp = pathlib.Path(tmp)
    objects = []
    for path in lua.glob('*.c'):
        if path.name in ('lua.c', 'luac.c', 'onelua.c'):
            continue
        obj = tmp / (path.stem + '.o')
        subprocess.run(['cc', '-O1', '-I' + str(lua), '-c', str(path), '-o', str(obj)], check=True)
        objects.append(str(obj))
    test = tmp / 'test.cpp'
    test.write_text('#include <lua.hpp>\n#include <cstdio>\n#include <cassert>\n#include <cstring>\n#include "remote/lua_result_json.h"\n' + r'''
int main() {
    lua_State* L = luaL_newstate();
    luaL_openlibs(L);
    const char* cases[] = {
        "local t={} for i=1,1000 do t['k'..i]=string.rep('x',32) end return t",
        "local t={} for i=1,1000 do t[i]=string.rep('x',32) end return t",
        "local t={} for i=1,1000 do t['k'..i]=string.rep('x',32) end return {nested=t,other=t}",
        "local t={} t.self=t return t",
        "return {}, true, 42, 'hello'"
    };
    for (int repeat=0; repeat<20; ++repeat) for (auto code : cases) {
        assert(luaL_dostring(L, code)==LUA_OK);
        int top=lua_gettop(L);
        for (int i=1; i<=top; ++i) {
            char buf[4096];
            auto size=remote_json::serialize(L, i, 1, buf, sizeof(buf));
            assert(size<=sizeof(buf));
            assert(lua_gettop(L)==top);
        }
        lua_pop(L, top);
        assert(lua_gettop(L)==0);
        assert(luaL_dostring(L, "return 1+1")==LUA_OK);
        char buf[4096];
        auto size=remote_json::serialize(L, lua_gettop(L), 1, buf, sizeof(buf));
        assert(size==1 && buf[0]=='2');
        lua_pop(L, 1);
        assert(lua_gettop(L)==0);
    }
    lua_close(L);
    puts("PASS: truncation, nesting, cycles, negative indices and follow-up results");
}
''')
    exe = tmp / 'test'
    subprocess.run(['c++', '-I' + str(lua), '-I' + str(root / 'src'), str(test),
                    str(root / 'src/remote/lua_result_json.cpp'), *objects, '-lm', '-ldl', '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
