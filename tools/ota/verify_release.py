#!/usr/bin/env python3
"""Validate a signed OTA release directory before it is published.

Usage: verify_release.py <artifacts-dir> <expected-tag>

Checks that every asset the rolling-release workflows upload exists and is
non-empty, that manifest.json names the expected tag, that its sizes and
SHA-256 digests match firmware.bin / firmware-full.bin /
firmware-full.bin.zz (which must inflate to firmware-full.bin) /
home-firmware.bin (the Heltec V3 home node image), and that
manifest.json.sig verifies against the public key compiled into the
firmware (kOtaSigningPubkey in src/ota_pubkey.cpp). A release that fails
any of these would be refused by devices, so the workflow stops before
touching the existing release.
"""

import hashlib
import json
import os
import re
import sys
import zlib

try:
    from nacl.exceptions import BadSignatureError
    from nacl.signing import VerifyKey
except ImportError:
    sys.stderr.write("This script needs PyNaCl. Install it with:\n  pip install pynacl\n")
    sys.exit(1)

REQUIRED_ASSETS = (
    "firmware.bin",
    "firmware-full.bin",
    "firmware-full.bin.zz",
    "home-firmware.bin",
    "manifest.json",
    "manifest.json.sig",
    "versions.json",
)

PUBKEY_SOURCE = os.path.join(os.path.dirname(__file__), "..", "..", "src", "ota_pubkey.cpp")


def fail(msg):
    sys.stderr.write(f"verify_release: {msg}\n")
    sys.exit(1)


def load_pubkey():
    with open(PUBKEY_SOURCE, encoding="utf-8") as f:
        src = f.read()
    m = re.search(r"kOtaSigningPubkey\[[^\]]*\]\s*=\s*\{([^}]*)\}", src)
    if not m:
        fail(f"kOtaSigningPubkey not found in {PUBKEY_SOURCE}")
    key = bytes(int(b, 16) for b in re.findall(r"0x([0-9a-fA-F]{2})", m.group(1)))
    if len(key) != 32:
        fail(f"kOtaSigningPubkey has {len(key)} bytes, expected 32")
    if not any(key):
        fail("kOtaSigningPubkey is the all-zero placeholder; devices would refuse every manifest")
    return key


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def main(argv):
    if len(argv) != 3:
        sys.stderr.write("usage: verify_release.py <artifacts-dir> <expected-tag>\n")
        sys.exit(2)
    root, tag = argv[1], argv[2]

    for name in REQUIRED_ASSETS:
        path = os.path.join(root, name)
        if not os.path.isfile(path) or os.path.getsize(path) == 0:
            fail(f"missing or empty asset: {name}")

    manifest_path = os.path.join(root, "manifest.json")
    with open(manifest_path, "rb") as f:
        manifest_bytes = f.read()
    with open(manifest_path + ".sig", "rb") as f:
        signature = f.read()
    if len(signature) != 64:
        fail(f"manifest.json.sig is {len(signature)} bytes, expected 64")

    try:
        VerifyKey(load_pubkey()).verify(manifest_bytes, signature)
    except BadSignatureError:
        fail("manifest.json.sig does not verify against kOtaSigningPubkey "
             "(wrong OTA_SIGNING_PRIVKEY secret?)")

    manifest = json.loads(manifest_bytes)
    if manifest.get("tag") != tag:
        fail(f"manifest tag {manifest.get('tag')!r} != expected {tag!r}")

    # Exact URL, not a suffix: a manifest pointing at another repo's
    # release with the same tag name must not pass.
    repo = os.environ.get("GITHUB_REPOSITORY", "ezmesh/ezos")
    expected_base = f"https://github.com/{repo}/releases/download/{tag}"

    for bin_name, size_key, sha_key, url_key in (
        ("firmware.bin", "size", "sha256", "bin_url"),
        ("firmware-full.bin", "full_size", "full_sha256", "full_bin_url"),
        ("firmware-full.bin.zz", "full_z_size", "full_z_sha256", "full_z_url"),
        ("home-firmware.bin", "home_size", "home_sha256", "home_bin_url"),
    ):
        path = os.path.join(root, bin_name)
        if manifest.get(size_key) != os.path.getsize(path):
            fail(f"manifest {size_key} does not match {bin_name}")
        if manifest.get(sha_key) != sha256_of(path):
            fail(f"manifest {sha_key} does not match {bin_name}")
        if manifest.get(url_key) != f"{expected_base}/{bin_name}":
            fail(f"manifest {url_key} does not point at {tag}/{bin_name}")

    if manifest.get("versions_size") != os.path.getsize(os.path.join(root, "versions.json")):
        fail("manifest versions_size does not match versions.json")
    if manifest.get("versions_sha256") != sha256_of(os.path.join(root, "versions.json")):
        fail("manifest versions_sha256 does not match versions.json")
    pkgs = manifest.get("packages", {})
    on_disk = sorted(f[:-len(".ezpkg")] for f in os.listdir(root) if f.endswith(".ezpkg"))
    if sorted(pkgs) != on_disk:
        fail(f"manifest packages {sorted(pkgs)} != release packages {on_disk}")
    for pid, digest in pkgs.items():
        if digest != sha256_of(os.path.join(root, f"{pid}.ezpkg")):
            fail(f"manifest packages[{pid!r}] does not match {pid}.ezpkg")

    # Devices write what the compressed stream inflates to, and check it
    # against full_sha256; make sure that is firmware-full.bin.
    with open(os.path.join(root, "firmware-full.bin.zz"), "rb") as f:
        inflated = zlib.decompress(f.read())
    with open(os.path.join(root, "firmware-full.bin"), "rb") as f:
        if inflated != f.read():
            fail("firmware-full.bin.zz does not inflate to firmware-full.bin")

    print(f"verify_release: {root} OK for {tag} (version {manifest.get('version')})")


if __name__ == "__main__":
    main(sys.argv)
