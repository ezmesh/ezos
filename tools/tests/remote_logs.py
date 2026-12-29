"""Host test for `ez_remote.py --logs`.

The --logs command runs a Lua chunk on the device that calls
services.log_persist. This test checks that every function the chunk
calls is defined by lua/services/log_persist.lua (the command broke once
when it still called a Logger service that no longer existed), and that
fetch_logs() falls back to the last boot error when the chunk fails.
"""
import re
import sys
import types
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools" / "remote"))
# ez_remote imports pyserial at module level; the functions under test
# never open a port, so a stub keeps the test free of that dependency.
sys.modules.setdefault("serial", types.ModuleType("serial"))
import ez_remote  # noqa: E402

lua = ez_remote.LOGS_LUA.format(lines=5)
mod = re.search(r"require\('([\w.]+)'\)", lua).group(1)
src = (ROOT / "lua" / (mod.replace(".", "/") + ".lua")).read_text()
for fn in re.findall(r"lp\.(\w+)\(", lua):
    assert re.search(rf"^function M\.{fn}\(", src, re.M), \
        f"{mod} has no function {fn}() used by --logs"


class Fake:
    def __init__(self, replies):
        self.replies = list(replies)
        self.calls = []

    def lua_exec(self, code):
        self.calls.append(code)
        r = self.replies.pop(0)
        if isinstance(r, Exception):
            raise r
        return r


f = Fake(["a\nb\n"])
assert ez_remote.fetch_logs(f, 2) == "a\nb"
assert "read_tail(2)" in f.calls[0]

f = Fake([RuntimeError("module not found"), "boom"])
assert ez_remote.fetch_logs(f) == "Boot error: boom"

f = Fake([RuntimeError("x"), None])
assert ez_remote.fetch_logs(f) == ""

print("remote_logs: ok")
