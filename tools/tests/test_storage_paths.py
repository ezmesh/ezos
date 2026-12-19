"""Compile the production path classifier without firmware dependencies."""
from pathlib import Path
import subprocess
import tempfile
s = Path('src/lua/bindings/storage_bindings.cpp').read_text()
classifier = s[s.index('static FSType getFSType'):s.index('// Legacy helper')]
with tempfile.TemporaryDirectory() as d:
    p = Path(d)
    (p/'test.cpp').write_text('#include <cstring>\n#include <cassert>\nenum class FSType { SD_CARD, LITTLEFS, EMBEDDED, VIRTUAL_ROOT, INVALID };\n' + classifier + r'''
int main() {
 const char* adjusted;
 for (auto path : {"/sd/../foo", "/sd/sub/../../bar", "/fs/..", "/img/../x", "/sd/x\\..\\y"})
   assert(getFSType(path, &adjusted) == FSType::INVALID);
 for (auto path : {"/sd/foo", "/sd/...", "/sd/a..b"})
   assert(getFSType(path, &adjusted) == FSType::SD_CARD);
}
'''.replace('int main()', '#include <initializer_list>\nint main()'))
    subprocess.run(['c++', str(p/'test.cpp'), '-o', str(p/'test')], check=True)
    subprocess.run([str(p/'test')], check=True)
assert 'memchr(path, \'\\0\', len)' in s
assert 'luaL_checkstring(L, 1)' not in s[:s.index('LUA_FUNCTION(l_storage_get_pref') ] if 'LUA_FUNCTION(l_storage_get_pref' in s else True
