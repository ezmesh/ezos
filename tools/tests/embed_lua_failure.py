"""Lua embedder failure handling (issue #459).

Runs scripts/embed_lua_scripts.py against a throwaway project tree with a
fake luac32 and checks that a compile error, run directly or through the
PlatformIO hook, fails with a non-zero status and deletes the generated
sources instead of leaving the previous build's Lua in place. Needs no
toolchain: run with python3 tools/tests/embed_lua_failure.py
"""
import runpy
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EMBEDDER = ROOT / 'scripts' / 'embed_lua_scripts.py'

# Stands in for luac32: reports 5.4 for the version probe, answers the
# integer-width probe as a LUA_32BITS build, rejects any
# source containing SYNTAX_ERROR and otherwise copies the source to -o.
FAKE_LUAC = '''#!/bin/sh
if [ "$1" = "-v" ]; then echo "Lua 5.4.7"; exit 0; fi
out="$3"; src="$4"
case "$src" in *probe.lua)
    # Width probe: a Lua 5.4 header with 4-byte Instruction/Integer/Number.
    printf '\\033LuaT\\000\\031\\223\\r\\n\\032\\n\\004\\004\\004' > "$out"; exit 0;;
esac
if grep -q SYNTAX_ERROR "$src"; then echo "luac: $src:1: syntax error" >&2; exit 1; fi
cp "$src" "$out"
'''


def make_project(tmp: Path, bad: bool) -> Path:
    shutil.copytree(ROOT / 'scripts', tmp / 'scripts')
    (tmp / 'lua').mkdir()
    (tmp / 'lua' / 'ok.lua').write_text('return 1\n')
    if bad:
        (tmp / 'lua' / 'broken.lua').write_text('local x = SYNTAX_ERROR (\n')
    (tmp / 'src' / 'lua').mkdir(parents=True)
    for name in ('embedded_lua_scripts.cpp', 'embedded_docs.cpp'):
        (tmp / 'src' / 'lua' / name).write_text('// stale output from an earlier build\n')
    luac = tmp / 'tools' / 'bin' / 'luac32'
    luac.parent.mkdir(parents=True)
    luac.write_text(FAKE_LUAC)
    luac.chmod(0o755)
    return tmp


def outputs(project: Path):
    return [project / 'src' / 'lua' / n for n in ('embedded_lua_scripts.cpp', 'embedded_docs.cpp')]


class FakeEnv:
    def __init__(self, project):
        self.project = project
        self.exit_code = None

    def get(self, key, default=None):
        return str(self.project) if key == 'PROJECT_DIR' else default

    def Exit(self, code):
        self.exit_code = code
        raise SystemExit(code)


def run_hook(project: Path):
    """Execute the embedder the way PlatformIO's SCons does."""
    env = FakeEnv(project)

    def scons_import(name):
        # SCons' Import() binds the exported name in the caller's globals.
        assert name == 'env'
        sys._getframe(1).f_globals['env'] = env
    globs = {'Import': scons_import}
    try:
        runpy.run_path(str(project / 'scripts' / 'embed_lua_scripts.py'),
                       init_globals=globs, run_name='SCons')
    except SystemExit as e:
        return e.code, env
    return 0, env


def main():
    # Direct run: luac error -> exit 1, stale outputs removed.
    with tempfile.TemporaryDirectory() as d:
        project = make_project(Path(d), bad=True)
        r = subprocess.run([sys.executable, str(project / 'scripts' / 'embed_lua_scripts.py')],
                           capture_output=True, text=True)
        assert r.returncode != 0, r.stdout + r.stderr
        assert 'broken.lua' in r.stdout and 'syntax error' in r.stdout, r.stdout
        for path in outputs(project):
            assert not path.exists(), f'stale {path.name} left behind'

    # PlatformIO hook: luac error -> env.Exit(1), outputs removed.
    with tempfile.TemporaryDirectory() as d:
        project = make_project(Path(d), bad=True)
        code, env = run_hook(project)
        assert code == 1 and env.exit_code == 1, (code, env.exit_code)
        for path in outputs(project):
            assert not path.exists()

    # PlatformIO hook: an unexpected exception (undecodable source) is not
    # swallowed as "not running under PlatformIO".
    with tempfile.TemporaryDirectory() as d:
        project = make_project(Path(d), bad=False)
        (project / 'lua' / 'latin1.lua').write_bytes(b'-- caf\xe9\nreturn 1\n')
        try:
            run_hook(project)
        except UnicodeDecodeError:
            pass
        else:
            raise AssertionError('UnicodeDecodeError was swallowed')
        for path in outputs(project):
            assert not path.exists()

    # Success: outputs regenerated, exit 0.
    with tempfile.TemporaryDirectory() as d:
        project = make_project(Path(d), bad=False)
        code, env = run_hook(project)
        assert code == 0 and env.exit_code is None, (code, env.exit_code)
        text = outputs(project)[0].read_text()
        assert 'AUTO-GENERATED' in text and 'stale' not in text

    print('embed_lua_failure: PASS')


if __name__ == '__main__':
    main()
