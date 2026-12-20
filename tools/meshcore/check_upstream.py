#!/usr/bin/env python3
"""Report upstream MeshCore protocol changes since the release ezOS was audited against.

Reads the pinned tag/commit from src/mesh/upstream.h, finds the latest
ripplebiz/MeshCore release, and lists the protocol-relevant files that
changed between the two. If anything is listed, re-check ezOS's
implementation against those diffs, then bump src/mesh/upstream.h.

Usage: python tools/meshcore/check_upstream.py [--diff]
Exit code: 0 = up to date, 1 = upstream protocol files changed, 2 = error.
Set GITHUB_TOKEN to avoid the anonymous API rate limit.
"""
import json
import os
import re
import sys
import urllib.request
from pathlib import Path

REPO = "ripplebiz/MeshCore"
HEADER = Path(__file__).resolve().parents[2] / "src" / "mesh" / "upstream.h"

# Files whose changes can affect the on-air format or routing behaviour
# that ezOS re-implements.
PROTOCOL_FILES = re.compile(
    r"^src/(Packet\.(h|cpp)|Mesh\.(h|cpp)|MeshCore\.h|Identity\.(h|cpp)|Utils\.(h|cpp)"
    r"|helpers/(AdvertDataHelpers|BaseChatMesh|TxtDataHelpers|ChannelDetails)\.(h|cpp))$"
)


def api(path):
    req = urllib.request.Request(f"https://api.github.com/repos/{REPO}/{path}",
                                 headers={"Accept": "application/vnd.github+json",
                                          "User-Agent": "ezos-meshcore-check"})
    token = os.environ.get("GITHUB_TOKEN")
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)


def main():
    text = HEADER.read_text()
    tag = re.search(r'MESHCORE_UPSTREAM_TAG\s+"([^"]+)"', text).group(1)
    commit = re.search(r'MESHCORE_UPSTREAM_COMMIT\s+"([0-9a-f]+)"', text).group(1)

    latest = api("releases/latest")["tag_name"]
    print(f"pinned:  {tag} ({commit[:10]})")
    print(f"latest:  {latest}")

    cmp = api(f"compare/{commit}...{latest}")
    changed = [f for f in cmp.get("files", []) if PROTOCOL_FILES.match(f["filename"])]
    print(f"commits since pin: {cmp.get('ahead_by', 0)}")
    if not changed:
        print("No protocol-relevant upstream changes.")
        return 0

    print("Protocol-relevant files changed upstream:")
    for f in changed:
        print(f"  {f['status']:9} {f['filename']} (+{f['additions']}/-{f['deletions']})")
        if "--diff" in sys.argv and f.get("patch"):
            print("\n".join("      " + line for line in f["patch"].splitlines()))
    print(f"\nFull diff: https://github.com/{REPO}/compare/{commit}...{latest}")
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:  # network / API / parse failure
        print(f"error: {e}", file=sys.stderr)
        sys.exit(2)
