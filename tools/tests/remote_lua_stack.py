"""Run: python3 tools/tests/remote_lua_stack.py /path/to/Esp32Lua/src/lua"""
import pathlib
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parents[2]
lua = pathlib.Path(sys.argv[1]).resolve()
source = (root / 'src/remote/remote_control.cpp').read_text()
serializer = source[source.index('// Forward declaration for recursive'):source.index('void RemoteControl::handleLuaExec')]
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
    test.write_text('#include <lua.hpp>\n#include <cstdio>\n#include <cassert>\n#include <cstring>\n' + serializer + r'''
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
            auto size=serializeLuaValue(L, i-top-1, buf, sizeof(buf), 0);
            assert(size<=sizeof(buf));
            assert(lua_gettop(L)==top);
        }
        lua_pop(L, top);
        assert(lua_gettop(L)==0);
        assert(luaL_dostring(L, "return 1+1")==LUA_OK);
        char buf[4096];
        auto size=serializeLuaValue(L, -1, buf, sizeof(buf), 0);
        assert(size==1 && buf[0]=='2');
        lua_pop(L, 1);
        assert(lua_gettop(L)==0);
    }
    lua_close(L);
    puts("PASS: truncation, nesting, cycles, negative indices and follow-up results");
}
''')
    exe = tmp / 'test'
    subprocess.run(['c++', '-I' + str(lua), str(test), *objects, '-lm', '-ldl', '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
