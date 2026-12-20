#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
lua tools/tests/backup/format.lua
python -c 'import zlib; from pathlib import Path; p=Path("/tmp/ezos-backup-zlib-test"); assert zlib.decompress(p.read_bytes())==b"abc\0"*40000; p.unlink(); print("zlib interoperability: PASS")'
python tools/tests/backup/crypto_interop.py
lua tools/tests/backup/service.lua
lua tools/tests/backup/ui.lua
