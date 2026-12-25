#!/usr/bin/env python3
"""The one place the ezOS base version comes from (issue #589).

Local builds (scripts/build_version.py) and the rolling-test workflow both
call base_version(), so a local build and a CI build of the same tree get
the same "major.minor.patch". The rolling-main workflow stamps the tag it
has just created, which is the value base_version() returns for that
commit.

The base is the newest v* release tag whose code HEAD contains, else
package.json's version. Release tags sit on a "[skip ci] chore(release)"
commit that only lands on main, so instead of the tag itself the check is
whether the commit it was cut from (its parent, or for a promotion merge
the branch it merged in) is an ancestor of HEAD. That makes a test-branch
checkout report the last main release it has been promoted into.

Run as a script it prints the base version:  python scripts/ezos_version.py
"""
import json
import os
import subprocess
import sys


def _git(root, *args):
    try:
        return subprocess.check_output(["git", *args], cwd=root, stderr=subprocess.DEVNULL,
                                       text=True).strip()
    except (OSError, subprocess.CalledProcessError):
        return ""


def _contains(root, commit):
    return subprocess.call(["git", "merge-base", "--is-ancestor", commit, "HEAD"], cwd=root,
                           stderr=subprocess.DEVNULL) == 0


def base_version(root):
    for t in _git(root, "tag", "--list", "v[0-9]*", "--sort=-v:refname").split():
        base = _git(root, "rev-parse", t + "^{commit}^")
        if not base:
            continue
        parents = _git(root, "rev-list", "--parents", "-n", "1", base).split()[1:]
        if _contains(root, base) or (len(parents) > 1 and _contains(root, parents[1])):
            return t[1:]
    try:
        with open(os.path.join(root, "package.json")) as f:
            return json.load(f).get("version") or "0.0.0"
    except (OSError, ValueError):
        return "0.0.0"


if __name__ == "__main__":
    here = os.path.dirname(os.path.abspath(__file__))
    print(base_version(sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(here)))
