#!/usr/bin/env bash
#
# Apply branch protection (rulesets) to main and test on
# github.com/ezmesh/ezos.
#
# What this enforces:
#   - All updates must come through a pull request (no direct pushes
#     from human accounts). PRs need 0 reviewers, so you can self-merge
#     -- the gate is just "go through a PR" -- but the merge button
#     still surfaces failed status checks for read-and-decide.
#   - Required status checks (REQUIRED_CHECKS below): the PR must pass
#     the Conventional Commits and version-bump checks from
#     .github/workflows/pr-checks.yml and the firmware builds, host
#     binding tests + console tests from .github/workflows/pr-build.yml. The context strings
#     are the job display names; keep them in sync with those files.
#     Each check must have run on at least one PR before this script is
#     applied, or GitHub can't match the name.
#   - No force-push, no deletion.
#
# Bypass for the auto-release workflow:
#   The "GitHub Actions" identity does not appear in the bypass-actor
#   picker on the free org plan, so the runner can't be added to the
#   rulesets' bypass list directly. The auto-release workflow pushes
#   over SSH using a write-enabled deploy key (repo secret
#   RELEASE_PUSH_KEY, public half registered as deploy key
#   "auto-release-push") and we add a DeployKey bypass actor here so
#   the push lands. (Deploy keys do NOT bypass rulesets implicitly
#   on GitHub today; the `pull_request` rule fires on every push,
#   including SSH/deploy-key auth, unless an explicit DeployKey
#   bypass actor is in `bypass_actors`. The actor_type `DeployKey`
#   covers any deploy key registered on the repo, so a single entry
#   bypasses all of them -- there is no per-key id to set, and the
#   API returns `actor_id: null`.) See CLAUDE.md "Rolling OTA
#   updates" for the wiring.
#
# Why rulesets, not classic branch protection:
#   Classic protection's "required_status_checks" applies to *every*
#   push and GITHUB_TOKEN can't bypass it. Rulesets support per-actor
#   bypass (and deploy-key exemption), which is what we want.
#
#   Classic protection on these branches is removed in the same step
#   to avoid two competing layers of policy.
#
# Why no `required_linear_history`:
#   We used to require linear history on both branches, which only
#   works as long as `test` is a strict superset of `main`. The moment
#   anything lands directly on `main` (hotfix, CI bootstrap commit),
#   the next `test -> main` promote PR can't merge cleanly within
#   that constraint -- the only conflict-resolution path is rebase +
#   force-push, which fights the rest of the policy. The trade is
#   "merge bubbles in `git log`" vs. "force-pushes whenever main
#   drifts"; for this repo the former is cheaper. `merge` is in
#   `allowed_merge_methods` so the promote PR's conflict-resolution
#   merge commits can land via the normal PR button.
#
# Run once. Re-running is idempotent: it snapshots existing
# ezos-branch-* rulesets, creates fresh ones, drops classic
# protection, then prunes the snapshotted IDs (create-then-delete,
# so a creation failure leaves the existing protection intact).
#
# Requires: gh auth login (admin on the repo).

set -euo pipefail

REPO=ezmesh/ezos

REQUIRED_CHECKS=(
    "Conventional Commits"
    "Version bump required"
    "Firmware (t-deck-plus)"
    "Firmware (t-deck-plus-sdcard)"
    "Binding tests"
    "Console tests"
)

required_checks_json() {
    # JSON array of {"context": ...} objects for the required_status_checks rule.
    printf '%s\n' "${REQUIRED_CHECKS[@]}" | jq -R '{context: .}' | jq -sc .
}

remove_classic_protection() {
    local branch=$1
    if gh api -X DELETE "repos/${REPO}/branches/${branch}/protection" 2>/dev/null; then
        echo "  ${branch}: classic branch protection removed"
    else
        echo "  ${branch}: no classic branch protection (skipping)"
    fi
}

list_stale_ruleset_ids() {
    # Print IDs of any existing ezos-branch-* rulesets, one per line.
    # Captured BEFORE creating the new ones so that a later cleanup pass
    # only removes the pre-existing entries, not the ones we just made.
    gh api "repos/${REPO}/rulesets" \
        --jq '.[] | select((.name | startswith("ezos-branch-")) or .name == "ezos-tag-release") | .id'
}

delete_ruleset_ids() {
    # Delete each ruleset ID passed on stdin. Safe to call with an empty
    # list; just logs nothing.
    while read -r id; do
        if [ -n "$id" ]; then
            gh api -X DELETE "repos/${REPO}/rulesets/$id" >/dev/null
            echo "  deleted stale ruleset $id"
        fi
    done
}

upsert_ruleset() {
    # Create the ruleset, or update it in place when one with the same
    # name exists. Ruleset names are unique per repo, so a rerun must
    # PUT to the existing id; updating in place also never leaves the
    # ref unprotected. Prints the ruleset id.
    local name=$1 payload=$2 id
    id=$(gh api "repos/${REPO}/rulesets" --jq ".[] | select(.name == \"${name}\") | .id" | head -1)
    if [ -n "$id" ]; then
        printf '%s\n' "$payload" | gh api --method PUT -H "Accept: application/vnd.github+json" \
            "repos/${REPO}/rulesets/${id}" --input - --jq .id
    else
        printf '%s\n' "$payload" | gh api --method POST -H "Accept: application/vnd.github+json" \
            "repos/${REPO}/rulesets" --input - --jq .id
    fi
}

create_ruleset() {
    local branch=$1
    local payload checks bypass
    checks=$(required_checks_json)
    # Only main receives release pushes (test-artifacts.yml commits
    # nothing back), so only main gets the DeployKey bypass.
    if [ "$branch" = main ]; then
        bypass='{ "actor_id": null, "actor_type": "DeployKey", "bypass_mode": "always" }'
    else
        bypass=''
    fi
    payload=$(cat <<EOF
{
  "name": "ezos-branch-${branch}",
  "target": "branch",
  "enforcement": "active",
  "bypass_actors": [ ${bypass} ],
  "conditions": {
    "ref_name": {
      "include": ["refs/heads/${branch}"],
      "exclude": []
    }
  },
  "rules": [
    { "type": "deletion" },
    { "type": "non_fast_forward" },
    {
      "type": "pull_request",
      "parameters": {
        "required_approving_review_count": 0,
        "dismiss_stale_reviews_on_push": false,
        "require_code_owner_review": false,
        "require_last_push_approval": false,
        "required_review_thread_resolution": false,
        "allowed_merge_methods": ["squash", "rebase", "merge"]
      }
    },
    {
      "type": "required_status_checks",
      "parameters": {
        "strict_required_status_checks_policy": false,
        "required_status_checks": ${checks}
      }
    }
  ]
}
EOF
)
    echo "Creating ruleset for ${branch}..."
    local resp
    resp=$(upsert_ruleset "ezos-branch-${branch}" "$payload" 2>&1) || {
        echo "  ${branch}: failed"
        echo "$resp" | head -3
        return 1
    }
    KEEP_IDS="${KEEP_IDS} ${resp}"
    echo "  ${branch}: ruleset ${resp} in place"
}

create_tag_ruleset() {
    # Release tags (vX.Y.Z) are created only by the main publish job
    # over the deploy key. Nobody else may create, move or delete them.
    # rolling-* tags are force-moved by the publish jobs with
    # GITHUB_TOKEN, which cannot be a bypass actor on the free plan, so
    # they are not covered here.
    local payload resp
    payload=$(cat <<EOF
{
  "name": "ezos-tag-release",
  "target": "tag",
  "enforcement": "active",
  "bypass_actors": [
    { "actor_id": null, "actor_type": "DeployKey", "bypass_mode": "always" }
  ],
  "conditions": { "ref_name": { "include": ["refs/tags/v*"], "exclude": [] } },
  "rules": [ { "type": "creation" }, { "type": "update" }, { "type": "deletion" } ]
}
EOF
)
    echo "Creating release tag ruleset..."
    resp=$(upsert_ruleset "ezos-tag-release" "$payload" 2>&1) || {
        echo "  tags: failed"; echo "$resp" | head -3; return 1; }
    KEEP_IDS="${KEEP_IDS} ${resp}"
    echo "  tags: ruleset ${resp} in place"
}

# Order matters: snapshot any pre-existing rulesets, then CREATE the
# new ones, then remove the old protection layers. With `set -euo
# pipefail`, a delete-then-create order would leave both branches
# fully unprotected (direct pushes, force-pushes, deletions all
# allowed) if create_ruleset failed mid-run. Create-then-delete keeps
# the existing protection in place if creation hits a transient API
# error, rate limit, or 422.
echo "Snapshotting any existing ezos-branch-* rulesets..."
STALE_IDS=$(list_stale_ruleset_ids)
if [ -n "$STALE_IDS" ]; then
    echo "  found $(echo "$STALE_IDS" | wc -l) stale ruleset(s) to remove after new ones are in place"
fi

KEEP_IDS=""
echo "Creating or updating rulesets..."
create_ruleset main
create_ruleset test
create_tag_ruleset

echo "Removing classic branch protection..."
remove_classic_protection main
remove_classic_protection test

if [ -n "$STALE_IDS" ]; then
    echo "Removing snapshotted stale rulesets..."
    # Rulesets updated in place above are kept; only leftovers go.
    printf '%s\n' "$STALE_IDS" | while read -r id; do
        case " ${KEEP_IDS} " in *" ${id} "*) ;; *) echo "$id" ;; esac
    done | delete_ruleset_ids
fi

echo "Done. Verify in https://github.com/${REPO}/settings/rules"
