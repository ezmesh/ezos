#!/bin/sh
# Discover and run every host test under tools/tests/ (issue #440).
#
#   sh tools/tests/run_all.sh
#
# Picked up automatically, so a new test only needs to be dropped in place:
#   tools/tests/*.lua      run with every interpreter in LUAS
#   tools/tests/*/run.sh   run with sh (LUA= set to the first of LUAS)
#   tools/tests/*.py       run with python3
#   tools/tests/*.cjs      run with node
#   tools/tests/*.cpp      compiled with $CXX and run
# Anything that cannot run here goes in the SKIP list below with a reason.
# A file or directory that matches none of these patterns and is not
# skipped fails the run, so a test in a new shape cannot be silently left out.
#
# Environment:
#   LUAS       space-separated Lua interpreters (default: tools/bin/lua32,
#              the firmware's LUA_32BITS build, plus lua5.4 if installed)
#   LUA_SRC    Esp32Lua C sources (.pio/libdeps/<env>/Esp32Lua/src/lua);
#              needed by remote_lua_stack.py. Without it that test fails
#              unless ALLOW_MISSING=1.
#   ALLOW_MISSING=1  report tests whose prerequisites are absent as skipped
#              instead of failing (for local runs; CI leaves it unset).
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
cd "$root" || exit 1

# <path relative to tools/tests>[@<interpreter basename>]|<reason>
SKIP='
bindings|own CI job (pr-build.yml "Binding tests") with a coverage gate
contour_field|runs in its own pr-build.yml step (needs numpy/scipy, compares against generated tables)
embedded_lua_dict.py|needs the generated src/lua/embedded_lua_scripts.cpp; runs after "Build firmware"
docs_site_smoke.cjs|needs Playwright and a served docs/ tree
run_all.sh|this runner
packages.lua@lua32|test inflates through io.popen, which the LUA_32BITS host build does not provide; runs on lua5.4
'

skip_reason() {
    printf '%s\n' "$SKIP" | while IFS='|' read -r key reason; do
        if [ "$key" = "$1" ]; then printf '%s' "$reason"; break; fi
    done
}

if [ -z "${LUAS:-}" ]; then
    LUAS=""
    [ -x tools/bin/lua32 ] && LUAS="tools/bin/lua32"
    if command -v lua5.4 >/dev/null 2>&1; then LUAS="$LUAS lua5.4"; fi
fi
if [ -z "$LUAS" ]; then
    echo "run_all: no Lua interpreter (build tools/bin/lua32 or install lua5.4)" >&2
    exit 1
fi
first_lua=$(echo $LUAS | cut -d' ' -f1)

pass=0; fail=0; skipped=0; failed=""
log=${TMPDIR:-/tmp}/ezos_run_all.$$
trap 'rm -f "$log" "$log.bin"' EXIT

run() {  # name, command...
    name=$1; shift
    if "$@" >"$log" 2>&1; then
        pass=$((pass + 1)); echo "PASS $name"
    else
        fail=$((fail + 1)); failed="$failed $name"
        echo "FAIL $name"; sed 's/^/    /' "$log" | tail -40
    fi
}

skip() {
    skipped=$((skipped + 1)); echo "SKIP $1 ($2)"
}

missing() {  # name, reason
    if [ "${ALLOW_MISSING:-}" = 1 ]; then skip "$1" "$2"; else
        fail=$((fail + 1)); failed="$failed $1"; echo "FAIL $1 ($2)"
    fi
}

for path in "$here"/*; do
    rel=${path#"$here"/}
    reason=$(skip_reason "$rel")
    if [ -n "$reason" ]; then skip "$rel" "$reason"; continue; fi
    case "$rel" in
    *.lua)
        for lua in $LUAS; do
            key="$rel@$(basename "$lua")"
            reason=$(skip_reason "$key")
            if [ -n "$reason" ]; then skip "$key" "$reason"; continue; fi
            run "$key" "$lua" "tools/tests/$rel"
        done ;;
    remote_lua_stack.py)
        if [ -n "${LUA_SRC:-}" ]; then
            run "$rel" python3 "tools/tests/$rel" "$LUA_SRC"
        else
            missing "$rel" "set LUA_SRC to the Esp32Lua sources"
        fi ;;
    *.py)
        run "$rel" python3 "tools/tests/$rel" ;;
    *.cjs)
        if command -v node >/dev/null 2>&1; then
            run "$rel" node "tools/tests/$rel"
        else
            missing "$rel" "install node"
        fi ;;
    *.cpp)
        run "$rel" sh -c "${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -o '$log.bin' 'tools/tests/$rel' && '$log.bin'" ;;
    *)
        if [ -f "$path/run.sh" ]; then
            run "$rel/run.sh" env LUA="$first_lua" sh "tools/tests/$rel/run.sh"
        else
            fail=$((fail + 1)); failed="$failed $rel"
            echo "FAIL $rel (not a recognised test; add a run.sh or a SKIP entry in tools/tests/run_all.sh)"
        fi ;;
    esac
done

echo "run_all: $pass passed, $fail failed, $skipped skipped"
[ "$fail" -eq 0 ] || { echo "failed:$failed"; exit 1; }
