# PlatformIO pre-build hook: stamp the firmware version and build id.
#
# EZOS_VERSION   release version. CI stamps the just-released version into
#                platformio.ini's custom_version (and passes it in the
#                EZOS_VERSION env var, which takes precedence); local builds use the
#                newest v* tag reachable from HEAD, else package.json.
# EZOS_BUILD_SHA commit the build came from. CI passes the full SHA in the
#                EZOS_BUILD_SHA env var (the firmware-update screen compares
#                it with manifest.sha); local builds use `git rev-parse` and
#                append "-dirty" when the tree has uncommitted changes.
# EZOS_BUILD_AT  optional ISO 8601 build time from the EZOS_BUILD_AT env var.
#
# Firmware shows "<version>+<first 7 of sha>", e.g. 0.1.1+6251f6b.
import json
import os
import subprocess

Import("env")  # noqa: F821  (provided by PlatformIO)

root = env.subst("$PROJECT_DIR")  # noqa: F821


def git(*args):
    try:
        return subprocess.check_output(["git", *args], cwd=root, stderr=subprocess.DEVNULL,
                                       text=True).strip()
    except (OSError, subprocess.CalledProcessError):
        return ""


build_sha = os.environ.get("EZOS_BUILD_SHA", "").strip()
if build_sha:
    # EZOS_VERSION wins over custom_version: only the t-deck-plus env has a
    # custom_version line, and CI passes the same version to the home node
    # build (heltec_v3_home) through this variable.
    version = (os.environ.get("EZOS_VERSION", "").strip()
               or env.GetProjectOption("custom_version", "") or "0.0.0")  # noqa: F821
else:
    # The newest release whose code HEAD contains. Release tags sit on a
    # "[skip ci] chore(release)" commit that only lands on main, so instead of
    # the tag itself, check that the commit it was cut from (its parent, or
    # for a promotion merge, the branch it merged in) is an ancestor of HEAD.
    def contains(commit):
        return subprocess.call(["git", "merge-base", "--is-ancestor", commit, "HEAD"], cwd=root,
                               stderr=subprocess.DEVNULL) == 0

    tag = ""
    for t in git("tag", "--list", "v[0-9]*", "--sort=-v:refname").split():
        base = git("rev-parse", t + "^{commit}^")
        if not base:
            continue
        parents = git("rev-list", "--parents", "-n", "1", base).split()[1:]
        if contains(base) or (len(parents) > 1 and contains(parents[1])):
            tag = t
            break
    if tag:
        version = tag[1:]
    else:
        try:
            with open(os.path.join(root, "package.json")) as f:
                version = json.load(f).get("version") or "0.0.0"
        except (OSError, ValueError):
            version = "0.0.0"
    build_sha = git("rev-parse", "--short=7", "HEAD")
    if build_sha and git("status", "--porcelain", "--untracked-files=no"):
        build_sha += "-dirty"

defines = [("EZOS_VERSION", env.StringifyMacro(version))]  # noqa: F821
if build_sha:
    defines.append(("EZOS_BUILD_SHA", env.StringifyMacro(build_sha)))  # noqa: F821
build_at = os.environ.get("EZOS_BUILD_AT", "").strip()
if build_at:
    defines.append(("EZOS_BUILD_AT", env.StringifyMacro(build_at)))  # noqa: F821
env.Append(CPPDEFINES=defines)  # noqa: F821
print(f"[build_version] {version}+{build_sha or 'unknown'}")
