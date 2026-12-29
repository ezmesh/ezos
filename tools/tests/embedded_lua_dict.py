"""Inflate every module in the generated src/lua/embedded_lua_scripts.cpp.

Run after a build (or `python scripts/embed_lua_scripts.py`). Checks that
each module inflates to exactly its recorded size, using the shared
dictionary when its `dict` flag is set (issue #390), and that the result
is Lua bytecode. The firmware decodes the same streams with the ROM tinfl
(src/util/ez_inflate.cpp).
"""
import re
import sys
import zlib
from pathlib import Path

GEN = Path(sys.argv[1] if len(sys.argv) > 1 else "src/lua/embedded_lua_scripts.cpp")
src = GEN.read_text()

arrays = {
    name: bytes(int(b, 16) for b in body.split(",") if b.strip())
    for name, body in re.findall(r"static const uint8_t (\w+)\[\] = \{([^}]*)\};", src)
}
m = re.search(r"Dictionary dict = \{lua_dict, (\d+), (\d+)\};", src)
assert m, "no shared dictionary declaration"
dict_csize, dict_size = int(m.group(1)), int(m.group(2))
zdict = b""
if dict_size:
    assert len(arrays["lua_dict"]) == dict_csize
    zdict = zlib.decompress(arrays["lua_dict"], -15)
    assert len(zdict) == dict_size <= 32 * 1024

entries = re.findall(r'\{"(\$[^"]+)", (\w+), (\d+), (\d+), ([01])\},', src)
assert entries, "no script entries"
for path, var, csize, size, has_dict in entries:
    data = arrays[var]
    assert len(data) == int(csize), path
    if has_dict == "1":
        d = zlib.decompressobj(-15, zdict=zdict)
    else:
        d = zlib.decompressobj(-15)
    out = d.decompress(data) + d.flush()
    assert d.eof and not d.unused_data, f"{path}: stream does not end cleanly"
    assert len(out) == int(size), f"{path}: {len(out)} != {size}"
    assert out[:4] == b"\x1bLua", f"{path}: not Lua bytecode"

print(f"ok: {len(entries)} modules, dictionary {dict_size} bytes ({dict_csize} deflated)")
