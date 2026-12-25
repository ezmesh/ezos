#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")"
# Usage: run.sh [seconds-per-target] [target ...]   (default: 60 s, all targets)
seconds=${1:-60}
shift || true
targets=("$@")
[ ${#targets[@]} -eq 0 ] && targets=(packet advert node_store remote remote_wifi rle datagram meshtastic emoji_text lua_bindings)
status=0
for target in "${targets[@]}"; do
    # Lua inputs are op streams; long ones add runtime, not coverage.
    max_len=65536; [ "$target" = lua_bindings ] && max_len=4096
    mkdir -p "artifacts/$target" "work/$target"
    cp corpus/"$target"/* "work/$target/"
    build/fuzz_"$target" "work/$target" -max_total_time="$seconds" \
        -max_len=$max_len -timeout=10 -rss_limit_mb=1024 \
        -artifact_prefix="artifacts/$target/" >"artifacts/$target/run.log" 2>&1 || status=1
    echo "== $target"
    grep -E "^Done|^#[0-9]+\s+DONE|ERROR|SUMMARY" "artifacts/$target/run.log" | tail -n 4
done
exit "$status"
