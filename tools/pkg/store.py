#!/usr/bin/env python3
"""Sign .ezpkg packages and build a signed store index (issue #206).

    store.py publish --channel main --base-url https://ezme.sh/packages/main \\
        --out artifacts/store [--revoked packages/revoked.json] \\
        [--replace-inputs] [--manifest artifacts/manifest.json] \\
        artifacts/*.ezpkg

For each input archive (as written by build_pkg.py, normally unsigned)
`publish` checks its structure and file hashes, signs the exact
manifest.json bytes with the Ed25519 seed in $STORE_SIGNING_PRIVKEY
(base64, the format tools/ota/gen_signing_key.py prints) and writes the
signed archive to <out>/<id>-<sha256[:12]>.ezpkg. Content-addressed names
mean a CDN can never serve a new index next to an old archive under the
same URL. It then writes <out>/index.json and the raw 64-byte detached
signature <out>/index.json.sig. A package whose version is listed in
--revoked is signed but left out of the index.

--replace-inputs overwrites each input with its signed copy (the rolling
release's <id>.ezpkg sideload assets). --manifest rewrites the OTA
manifest's `packages` digests to match, so run this before
tools/ota/sign_manifest.py.

Index format (verified on the device by lua/util/store_index.lua and on
the host by verify_store.py):

    {"format": 1, "channel": "main", "generated": "<ISO-8601 UTC>",
     "packages": [{"id", "name", "summary", "version", "api",
                   "min_firmware", "category", "url", "size", "sha256",
                   "manifest_sha256"}],
     "revoked": [{"id", "version" | "manifest_sha256", "reason"?}]}
"""

import argparse
import base64
import datetime
import hashlib
import json
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build_pkg  # noqa: E402

FORMAT = 1


def signing_key():
    try:
        from nacl.signing import SigningKey
    except ImportError:
        raise build_pkg.PkgError("needs PyNaCl: pip install pynacl")
    seed_b64 = os.environ.get("STORE_SIGNING_PRIVKEY")
    if not seed_b64:
        raise build_pkg.PkgError("STORE_SIGNING_PRIVKEY is not set")
    seed = base64.b64decode(seed_b64)
    if len(seed) != 32:
        raise build_pkg.PkgError("STORE_SIGNING_PRIVKEY must decode to 32 bytes")
    return SigningKey(seed)


def parse(path):
    """Return (manifest dict, manifest bytes, [(name, method, size, data)])."""
    entries = build_pkg.read_pkg(path)
    if not entries or entries[0][0] != "manifest.json" or entries[0][1] != 0:
        raise build_pkg.PkgError(f"{path}: first entry must be a stored manifest.json")
    mbytes = entries[0][3]
    manifest = json.loads(mbytes)
    build_pkg.check_manifest_fields(manifest)
    files = [e for e in entries[1:] if e[0] != "manifest.sig"]
    listed = {f["path"]: f for f in manifest.get("files", [])}
    if sorted(listed) != sorted(e[0] for e in files):
        raise build_pkg.PkgError(f"{path}: archive entries do not match the manifest file list")
    for name, _, size, data in files:
        f = listed[name]
        if f["size"] != size or hashlib.sha256(data).hexdigest() != f["sha256"].lower():
            raise build_pkg.PkgError(f"{path}: {name} does not match its manifest hash")
    return manifest, mbytes, entries


def sign_archive(path, sk):
    """Signed archive bytes for `path` (an existing manifest.sig is replaced)."""
    manifest, mbytes, entries = parse(path)
    sig = sk.sign(mbytes).signature
    out = [build_pkg.encode_entry("manifest.json", mbytes, False),
           build_pkg.encode_entry("manifest.sig", sig, False)]
    for name, method, _, data in entries[1:]:
        if name == "manifest.sig":
            continue
        out.append(build_pkg.encode_entry(name, data, method == 1))
    blob = build_pkg.MAGIC + struct.pack("<BBH", 0, 0, len(out)) + b"".join(out)
    return manifest, mbytes, blob


def index_entry(manifest, mbytes, blob, url):
    e = {
        "id": manifest["id"],
        "name": manifest["name"],
        "summary": manifest.get("summary", ""),
        "version": manifest["version"],
        "api": manifest["api"],
        "category": manifest.get("category", "apps"),
        "url": url,
        "size": len(blob),
        "sha256": hashlib.sha256(blob).hexdigest(),
        "manifest_sha256": hashlib.sha256(mbytes).hexdigest(),
    }
    if manifest.get("min_firmware"):
        e["min_firmware"] = manifest["min_firmware"]
    return e


def load_revoked(path):
    if not path or not os.path.exists(path):
        return []
    with open(path, "r", encoding="utf-8") as fh:
        doc = json.load(fh)
    items = doc.get("revoked", doc) if isinstance(doc, dict) else doc
    out = []
    for r in items:
        if not isinstance(r, dict) or not isinstance(r.get("id"), str):
            raise build_pkg.PkgError(f"bad revoked entry {r!r}")
        if not (r.get("version") or r.get("manifest_sha256")):
            raise build_pkg.PkgError(f"revoked entry for {r['id']} needs version or manifest_sha256")
        out.append({k: r[k] for k in ("id", "version", "manifest_sha256", "reason") if k in r})
    return out


def publish(args):
    sk = signing_key()
    revoked = load_revoked(args.revoked)
    os.makedirs(args.out, exist_ok=True)
    entries, seen, signed_digests = [], set(), {}
    for path in sorted(args.packages):
        manifest, mbytes, blob = sign_archive(path, sk)
        if manifest["id"] in seen:
            raise build_pkg.PkgError(f"duplicate package id {manifest['id']}")
        seen.add(manifest["id"])
        digest = hashlib.sha256(blob).hexdigest()
        if args.replace_inputs:
            with open(path, "wb") as fh:
                fh.write(blob)
            signed_digests[os.path.basename(path)[:-len(".ezpkg")]] = digest
        msha = hashlib.sha256(mbytes).hexdigest()
        if any(r["id"] == manifest["id"] and (r.get("version") == manifest["version"]
                                              or r.get("manifest_sha256") == msha)
               for r in revoked):
            # A withdrawn version stays out of the index until its
            # version is bumped; the sideload asset is still signed.
            sys.stderr.write(f"skipped {manifest['id']} {manifest['version']}: revoked\n")
            continue
        name = f"{manifest['id']}-{digest[:12]}.ezpkg"
        with open(os.path.join(args.out, name), "wb") as fh:
            fh.write(blob)
        entries.append(index_entry(manifest, mbytes, blob, args.base_url.rstrip("/") + "/" + name))
        sys.stderr.write(f"signed {manifest['id']} {manifest['version']} -> {name}\n")
    entries.sort(key=lambda e: e["id"])
    index = {
        "format": FORMAT,
        "channel": args.channel,
        "generated": args.generated or datetime.datetime.now(datetime.timezone.utc)
        .strftime("%Y-%m-%dT%H:%M:%SZ"),
        "packages": entries,
        "revoked": revoked,
    }
    ibytes = json.dumps(index, sort_keys=True, separators=(",", ":")).encode("ascii")
    with open(os.path.join(args.out, "index.json"), "wb") as fh:
        fh.write(ibytes)
    with open(os.path.join(args.out, "index.json.sig"), "wb") as fh:
        fh.write(sk.sign(ibytes).signature)
    if args.manifest:
        if not args.replace_inputs:
            raise build_pkg.PkgError("--manifest needs --replace-inputs")
        with open(args.manifest, "r", encoding="utf-8") as fh:
            m = json.load(fh)
        m["packages"] = dict(sorted(signed_digests.items()))
        with open(args.manifest, "w", encoding="utf-8") as fh:
            json.dump(m, fh, sort_keys=True, separators=(",", ":"))
    sys.stderr.write(f"wrote {args.out}/index.json ({len(entries)} packages)\n")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("publish", help="sign packages and write a signed index")
    p.add_argument("packages", nargs="+")
    p.add_argument("--channel", required=True, choices=["main", "test"])
    p.add_argument("--base-url", required=True, help="URL of the directory the files are served from")
    p.add_argument("--out", required=True)
    p.add_argument("--revoked", help="JSON list (or {revoked: [...]}) of withdrawn versions")
    p.add_argument("--replace-inputs", action="store_true")
    p.add_argument("--manifest", help="OTA manifest.json whose packages digests to update")
    p.add_argument("--generated", help="override the index timestamp (tests)")
    args = ap.parse_args(argv)
    try:
        publish(args)
    except (build_pkg.PkgError, OSError, ValueError, KeyError) as e:
        sys.stderr.write(f"error: {e}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
