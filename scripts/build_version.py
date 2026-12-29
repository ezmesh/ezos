# PlatformIO pre-build hook: stamp the firmware version and build id.
#
# One scheme for CI and local builds (issue #589). The base version always
# comes from scripts/ezos_version.py (newest release tag HEAD contains):
#
#   rolling-main  0.1.3                 CI passes EZOS_VERSION / custom_version
#   rolling-test  0.1.2+test.<sha7>     CI passes EZOS_VERSION / custom_version
#   local         0.1.2+dev.<sha7>      computed here
#
# EZOS_BUILD_SHA commit the build came from. CI passes the full SHA; local
#                builds use `git rev-parse` and append "-dirty" when the tree
#                has uncommitted changes.
# EZOS_BUILD_AT  ISO 8601 UTC time. CI passes the build time. Local builds
#                use HEAD's commit time, so OTA (homeota::decide and
#                services/update_check) can order a local build against
#                signed releases of the same base version: a release built
#                after the local commit is offered as newer. The commit time
#                rather than the build time keeps a local build of an old
#                commit from raising the downgrade floor past releases that
#                contain newer code.
#
# The firmware shows EZOS_VERSION, plus "+<sha7>" when it carries no build
# metadata of its own (main builds), plus "-dirty".
import os
import subprocess
import sys

Import("env")  # noqa: F821  (provided by PlatformIO)

root = env.subst("$PROJECT_DIR")  # noqa: F821
sys.path.insert(0, os.path.join(root, "scripts"))
from ezos_version import _git, base_version  # noqa: E402

build_sha = os.environ.get("EZOS_BUILD_SHA", "").strip()
build_at = os.environ.get("EZOS_BUILD_AT", "").strip()
if build_sha:
    # EZOS_VERSION wins over custom_version: only the t-deck-plus env has a
    # custom_version line, and CI passes the same version to the home node
    # build (heltec_v3_home) through this variable.
    version = (os.environ.get("EZOS_VERSION", "").strip()
               or env.GetProjectOption("custom_version", "") or "0.0.0")  # noqa: F821
else:
    build_sha = _git(root, "rev-parse", "--short=7", "HEAD")
    version = base_version(root)
    if build_sha:
        version += "+dev." + build_sha
        if _git(root, "status", "--porcelain", "--untracked-files=no"):
            build_sha += "-dirty"
        if not build_at:
            try:
                build_at = subprocess.check_output(
                    ["git", "-c", "log.showSignature=false", "show", "-s",
                     "--date=format-local:%Y-%m-%dT%H:%M:%SZ", "--format=%cd", "HEAD"],
                    cwd=root, env=dict(os.environ, TZ="UTC"), stderr=subprocess.DEVNULL,
                    text=True).strip()
            except (OSError, subprocess.CalledProcessError):
                build_at = ""
    else:
        version += "+dev"

defines = [("EZOS_VERSION", env.StringifyMacro(version))]  # noqa: F821
if build_sha:
    defines.append(("EZOS_BUILD_SHA", env.StringifyMacro(build_sha)))  # noqa: F821
if len(build_at) == 20:
    defines.append(("EZOS_BUILD_AT", env.StringifyMacro(build_at)))  # noqa: F821
env.Append(CPPDEFINES=defines)  # noqa: F821
print(f"[build_version] {version} sha={build_sha or 'unknown'} at={build_at or '-'}")
