#!/usr/bin/env python3
"""Verify a package store directory before it is published (issue #206).

    verify_store.py DIR --channel main [--pubkey HEX] [--base-url URL]
                    [--stage OUT]

DIR holds index.json, index.json.sig and the archives the index names
(by the basename of each `url`). Checks, all against the store public
key (default: the one embedded in src/store_pubkey.cpp):

  * index.json.sig is a valid Ed25519 signature over index.json;
  * format, channel and generated fields, and every entry's fields, are
    well formed (the same rules as lua/util/store_index.lua);
  * with --base-url, every url starts with it;
  * each archive matches the entry's size and sha256, its manifest.json
    matches manifest_sha256 and agrees with the entry (id, version, api,
    name), carries a manifest.sig that verifies, and every file inside
    matches its manifest hash;
  * no listed version is also in `revoked`.

--stage copies index.json, the signature and the archives into OUT
(creating it), so CI copies exactly the verified files to Pages.
Exit status 0 = valid, 1 = invalid (reason on stderr). Needs PyNaCl.
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build_pkg  # noqa: E402

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
HEX64 = re.compile(r"^[0-9a-fA-F]{64}$")
SEMVER = re.compile(r"^v?\d+\.\d+\.\d+")
PRINTABLE = re.compile(r"^[\x20-\x7e]*$")


class Invalid(Exception):
    pass


def embedded_pubkey():
    with open(os.path.join(ROOT, "src", "store_pubkey.cpp"), "r", encoding="utf-8") as fh:
        src = fh.read()
    body = src[src.index("kStoreSigningPubkey"):]
    body = body[body.index("{") + 1:body.index("}")]
    raw = bytes(int(x, 16) for x in re.findall(r"0x([0-9a-fA-F]{2})", body))
    if len(raw) != 32:
        raise Invalid("could not read kStoreSigningPubkey")
    return raw


def verify_sig(pub, msg, sig):
    from nacl.exceptions import BadSignatureError
    from nacl.signing import VerifyKey
    try:
        VerifyKey(pub).verify(msg, sig)
        return True
    except BadSignatureError:
        return False


def check_entry(e):
    def need(cond, what):
        if not cond:
            raise Invalid(f"entry {e.get('id')!r}: bad {what}")
    need(isinstance(e.get("id"), str) and re.match(r"^[a-z0-9_]{1,12}$", e["id"]), "id")
    need(isinstance(e.get("name"), str) and 1 <= len(e["name"]) <= 32
         and PRINTABLE.match(e["name"]), "name")
    need(e.get("summary") is None or (isinstance(e["summary"], str) and len(e["summary"]) <= 80
                                       and PRINTABLE.match(e["summary"])), "summary")
    need(isinstance(e.get("version"), str) and SEMVER.match(e["version"]), "version")
    need(isinstance(e.get("api"), int) and e["api"] >= 1, "api")
    need(e.get("min_firmware") is None or SEMVER.match(str(e["min_firmware"])), "min_firmware")
    need(e.get("category") is None or re.match(r"^[a-z_]+$", str(e["category"])), "category")
    need(isinstance(e.get("url"), str) and re.match(r"^https?://[\w.\-:/]+$", e["url"]), "url")
    need(isinstance(e.get("size"), int) and e["size"] > 0, "size")
    need(isinstance(e.get("sha256"), str) and HEX64.match(e["sha256"]), "sha256")
    need(isinstance(e.get("manifest_sha256"), str) and HEX64.match(e["manifest_sha256"]),
         "manifest_sha256")


def check_archive(path, e, pub):
    with open(path, "rb") as fh:
        blob = fh.read()
    if len(blob) != e["size"]:
        raise Invalid(f"{e['id']}: size {len(blob)} != index {e['size']}")
    if hashlib.sha256(blob).hexdigest() != e["sha256"].lower():
        raise Invalid(f"{e['id']}: archive sha256 does not match the index")
    try:
        entries = build_pkg.read_pkg(path)
    except (build_pkg.PkgError, ValueError, IndexError, UnicodeDecodeError) as err:
        raise Invalid(f"{e['id']}: unreadable archive: {err}")
    if len(entries) < 2 or entries[0][0] != "manifest.json" or entries[1][0] != "manifest.sig":
        raise Invalid(f"{e['id']}: archive must start with manifest.json, manifest.sig")
    mbytes, sig = entries[0][3], entries[1][3]
    if hashlib.sha256(mbytes).hexdigest() != e["manifest_sha256"].lower():
        raise Invalid(f"{e['id']}: manifest_sha256 does not match")
    if len(sig) != 64 or not verify_sig(pub, mbytes, sig):
        raise Invalid(f"{e['id']}: manifest.sig does not verify")
    m = json.loads(mbytes)
    for k in ("id", "version", "api", "name"):
        if m.get(k) != e.get(k):
            raise Invalid(f"{e['id']}: manifest {k} {m.get(k)!r} != index {e.get(k)!r}")
    listed = {f["path"]: f for f in m.get("files", [])}
    files = entries[2:]
    if sorted(listed) != sorted(x[0] for x in files):
        raise Invalid(f"{e['id']}: archive entries do not match the manifest")
    for name, _, size, data in files:
        f = listed[name]
        if f["size"] != size or hashlib.sha256(data).hexdigest() != f["sha256"].lower():
            raise Invalid(f"{e['id']}: {name} does not match its manifest hash")


def verify(directory, channel, pub, base_url=None):
    with open(os.path.join(directory, "index.json"), "rb") as fh:
        raw = fh.read()
    with open(os.path.join(directory, "index.json.sig"), "rb") as fh:
        sig = fh.read()
    if len(sig) != 64 or not verify_sig(pub, raw, sig):
        raise Invalid("index.json.sig does not verify against the store key")
    doc = json.loads(raw)
    if doc.get("format") != 1:
        raise Invalid("unsupported index format")
    if doc.get("channel") != channel:
        raise Invalid(f"index channel {doc.get('channel')!r} != {channel!r}")
    if not isinstance(doc.get("generated"), str):
        raise Invalid("index has no generated timestamp")
    pkgs = doc.get("packages")
    if not isinstance(pkgs, list):
        raise Invalid("index has no packages list")
    revoked = doc.get("revoked", [])
    if not isinstance(revoked, list):
        raise Invalid("revoked must be a list")
    seen, files = set(), []
    for e in pkgs:
        check_entry(e)
        if e["id"] in seen:
            raise Invalid(f"duplicate id {e['id']}")
        seen.add(e["id"])
        if base_url and not e["url"].startswith(base_url.rstrip("/") + "/"):
            raise Invalid(f"{e['id']}: url {e['url']} is not under {base_url}")
        for r in revoked:
            if r.get("id") == e["id"] and (r.get("version") == e["version"]
                                           or r.get("manifest_sha256") == e["manifest_sha256"]):
                raise Invalid(f"{e['id']} {e['version']} is listed and revoked")
        name = e["url"].rsplit("/", 1)[-1]
        path = os.path.join(directory, name)
        if not os.path.exists(path):
            raise Invalid(f"{e['id']}: {name} missing")
        check_archive(path, e, pub)
        files.append(name)
    return doc, files


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("directory")
    ap.add_argument("--channel", required=True)
    ap.add_argument("--pubkey", help="store public key as hex (default: src/store_pubkey.cpp)")
    ap.add_argument("--base-url")
    ap.add_argument("--stage", help="copy the verified files into this directory")
    args = ap.parse_args(argv)
    try:
        pub = bytes.fromhex(args.pubkey) if args.pubkey else embedded_pubkey()
        doc, files = verify(args.directory, args.channel, pub, args.base_url)
        if args.stage:
            os.makedirs(args.stage, exist_ok=True)
            for name in ["index.json", "index.json.sig"] + files:
                shutil.copyfile(os.path.join(args.directory, name), os.path.join(args.stage, name))
    except (Invalid, OSError, ValueError, KeyError) as e:
        sys.stderr.write(f"invalid: {e}\n")
        return 1
    print(f"ok: {args.channel} index {doc['generated']}, {len(files)} packages")
    return 0


if __name__ == "__main__":
    sys.exit(main())
