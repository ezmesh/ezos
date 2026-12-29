#!/usr/bin/env bash
# Verify that a release commit produced by the build job only carries
# the changelog/version bookkeeping that `xtr-changelog release` writes.
#
# The publish job pushes this commit to the protected branch with a key
# that bypasses review. The build job runs third-party code (npm, pip,
# PlatformIO), so the publish job must not trust whatever tree it hands
# over: the commit must have exactly one parent (the reviewed commit),
# touch only the allowlisted files, and change nothing in package.json /
# package-lock.json except the top-level version fields.
#
# Usage: check_release_commit.sh <release-commit> <expected-parent>
set -euo pipefail

RELEASE="$1"
PARENT="$2"

fail() { echo "::error::$*" >&2; exit 1; }

PARENTS=$(git rev-list --parents -n 1 "$RELEASE" | cut -d' ' -f2-)
[ "$PARENTS" = "$(git rev-parse "$PARENT")" ] \
    || fail "release commit must have exactly one parent, ${PARENT}"

ALLOWED='^(CHANGELOG\.md|changelog/versions\.json|changelog/archive\.json|package\.json|package-lock\.json)$'
while IFS=$'\t' read -r status path; do
    [ "$status" = "M" ] || [ "$status" = "A" ] \
        || fail "release commit has unexpected change type ${status} on ${path}"
    [[ "$path" =~ $ALLOWED ]] \
        || fail "release commit touches ${path}, which is outside the release allowlist"
done < <(git diff --no-renames --name-status "$PARENT" "$RELEASE")

# package.json / package-lock.json: identical once the top-level
# version fields are removed. A change to scripts or dependencies would
# otherwise slip through under a release commit.
strip_versions() {
    python3 -c '
import json, sys
j = json.load(sys.stdin)
j.pop("version", None)
j.get("packages", {}).get("", {}).pop("version", None)
sys.stdout.write(json.dumps(j, sort_keys=True))
'
}
for f in package.json package-lock.json; do
    a=$(git show "${PARENT}:${f}" | strip_versions)
    b=$(git show "${RELEASE}:${f}" | strip_versions)
    [ "$a" = "$b" ] || fail "${f} changed beyond its version field in the release commit"
done

echo "release commit ${RELEASE} verified against ${PARENT}"
