#!/usr/bin/env python3
"""Build and inspect ezOS .ezpkg packages.

    build_pkg.py build packages/wasteland [-o out.ezpkg] [--sign]
    build_pkg.py inspect out.ezpkg

`build` reads packages/<id>/manifest.json (the source manifest), collects
the listed files, fills in each file's size and sha256 plus
install_size, and writes the .ezpkg. With --sign, the final manifest is
signed with the Ed25519 seed in $STORE_SIGNING_PRIVKEY (base64, the
format tools/ota/gen_signing_key.py prints) and stored as manifest.sig.
The store index entry for the package is printed as JSON on stdout.

Source manifest `files` entries are either a path string or an object
{"path": "main.lua", "src": "../../lua/screens/games/example.lua"};
`src` (relative to the package directory) lets a package reuse a file
that still lives in the firmware tree, and is dropped from the built
manifest. When `files` is omitted, every file in the package directory
except manifest.json is included.

Archive layout (all integers little-endian; reader: lua/util/ezpkg.lua):

    "EZPKG1" | flags u8 = 0 | reserved u8 = 0 | entry_count u16
    per entry: name_len u8 | name | method u8 (0 stored, 1 zlib)
               | size u32 | stored_len u32 | data

Entry 1 is manifest.json (stored), entry 2 the optional manifest.sig.
"""

import argparse
import base64
import hashlib
import json
import os
import re
import struct
import sys
import zlib

MAGIC = b"EZPKG1"
MAX_FILE = 1024 * 1024
MAX_ENTRIES = 256
MAX_NAME = 96
PATH_SEG = re.compile(r"^[A-Za-z0-9_.\-]+$")
SEMVER = re.compile(r"^v?\d+\.\d+\.\d+")
PRINTABLE = re.compile(r"^[\x20-\x7e]*$")


class PkgError(Exception):
    pass


def valid_path(p):
    if not isinstance(p, str) or not p or len(p) > MAX_NAME:
        return False
    segs = p.split("/")
    if len(segs) > 4:
        return False
    return all(s and not s.startswith(".") and PATH_SEG.match(s) for s in segs)


def check_manifest_fields(m):
    """Mirror of ezpkg.validate_manifest for the fields the author writes."""
    if not isinstance(m.get("id"), str) or not re.match(r"^[a-z0-9_]{1,12}$", m["id"]):
        raise PkgError("id must be 1-12 chars of a-z 0-9 _")
    if m["id"] in ("inbox", "store"):
        raise PkgError("id '%s' is reserved" % m["id"])
    name = m.get("name")
    if not isinstance(name, str) or not (1 <= len(name) <= 32) or not PRINTABLE.match(name):
        raise PkgError("name must be 1-32 printable ASCII chars")
    summary = m.get("summary")
    if summary is not None and (not isinstance(summary, str) or len(summary) > 80
                                or not PRINTABLE.match(summary)):
        raise PkgError("summary must be printable ASCII, max 80 chars")
    if not isinstance(m.get("version"), str) or not SEMVER.match(m["version"]):
        raise PkgError("version must be MAJOR.MINOR.PATCH")
    if not isinstance(m.get("api"), int) or m["api"] < 1:
        raise PkgError("api must be a positive integer")
    if "min_firmware" in m and not SEMVER.match(str(m["min_firmware"])):
        raise PkgError("min_firmware must be MAJOR.MINOR.PATCH")
    if "category" in m and not re.match(r"^[a-z_]+$", str(m["category"])):
        raise PkgError("category must be lowercase letters")
    if "icon" in m and not PRINTABLE.match(str(m["icon"])):
        raise PkgError("icon must be ASCII")
    for p in m.get("permissions", []):
        if not isinstance(p, str) or not re.match(r"^[a-z_]+$", p):
            raise PkgError(f"bad permission {p!r}")


def collect_files(pkg_dir, src_manifest):
    """Return [(archive_path, bytes)] in manifest order."""
    entries = src_manifest.get("files")
    if entries is None:
        entries = []
        for root, dirs, files in os.walk(pkg_dir):
            dirs[:] = sorted(d for d in dirs if not d.startswith("."))
            for f in sorted(files):
                full = os.path.join(root, f)
                rel = os.path.relpath(full, pkg_dir).replace(os.sep, "/")
                if rel != "manifest.json" and not f.startswith("."):
                    entries.append(rel)
    out, seen = [], set()
    for e in entries:
        if isinstance(e, str):
            path, src = e, e
        elif isinstance(e, dict) and "path" in e:
            path, src = e["path"], e.get("src", e["path"])
        else:
            raise PkgError(f"bad files entry {e!r}")
        if not valid_path(path) or path in ("manifest.json", "manifest.sig"):
            raise PkgError(f"bad file path {path!r}")
        if path in seen:
            raise PkgError(f"duplicate file {path}")
        seen.add(path)
        with open(os.path.join(pkg_dir, src), "rb") as fh:
            data = fh.read()
        if len(data) > MAX_FILE:
            raise PkgError(f"{path} is larger than 1 MiB")
        out.append((path, data))
    if not out:
        raise PkgError("package has no files")
    if len(out) > MAX_ENTRIES - 2:
        raise PkgError("too many files")
    return out


def encode_entry(name, data, compress=True):
    method, stored = 0, data
    if compress and name not in ("manifest.json", "manifest.sig") and data:
        packed = zlib.compress(data, 9)
        if len(packed) < len(data):
            method, stored = 1, packed
    nb = name.encode("ascii")
    return struct.pack("<B", len(nb)) + nb + struct.pack("<BII", method, len(data), len(stored)) + stored


def build(pkg_dir, out_path=None, sign=False, compress=True):
    with open(os.path.join(pkg_dir, "manifest.json"), "r", encoding="utf-8") as fh:
        src = json.load(fh)
    check_manifest_fields(src)
    files = collect_files(pkg_dir, src)

    manifest = {k: v for k, v in src.items() if k != "files"}
    manifest["files"] = [
        {"path": p, "size": len(d), "sha256": hashlib.sha256(d).hexdigest()} for p, d in files
    ]
    manifest["install_size"] = sum(len(d) for _, d in files)
    entry = manifest.get("entry")
    if not (isinstance(entry, str) and entry.endswith(".lua") and entry in dict(files)):
        raise PkgError("entry must name a listed .lua file")
    mbytes = json.dumps(manifest, separators=(",", ":")).encode("ascii")

    sig = None
    if sign:
        try:
            from nacl.signing import SigningKey
        except ImportError:
            raise PkgError("--sign needs PyNaCl: pip install pynacl")
        seed_b64 = os.environ.get("STORE_SIGNING_PRIVKEY")
        if not seed_b64:
            raise PkgError("STORE_SIGNING_PRIVKEY is not set")
        seed = base64.b64decode(seed_b64)
        if len(seed) != 32:
            raise PkgError("STORE_SIGNING_PRIVKEY must decode to 32 bytes")
        sig = SigningKey(seed).sign(mbytes).signature

    entries = [encode_entry("manifest.json", mbytes, compress)]
    if sig:
        entries.append(encode_entry("manifest.sig", sig, compress))
    entries += [encode_entry(p, d, compress) for p, d in files]
    blob = MAGIC + struct.pack("<BBH", 0, 0, len(entries)) + b"".join(entries)

    if out_path is None:
        out_path = os.path.join("build", "packages", f"{manifest['id']}-{manifest['version']}.ezpkg")
    os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
    with open(out_path, "wb") as fh:
        fh.write(blob)

    return out_path, {
        "id": manifest["id"],
        "name": manifest["name"],
        "summary": manifest.get("summary", ""),
        "version": manifest["version"],
        "api": manifest["api"],
        "min_firmware": manifest.get("min_firmware"),
        "category": manifest.get("category"),
        "size": len(blob),
        "sha256": hashlib.sha256(blob).hexdigest(),
        "manifest_sha256": hashlib.sha256(mbytes).hexdigest(),
        "signed": sig is not None,
    }


def read_pkg(path):
    """Parse an .ezpkg; returns [(name, method, size, data)]."""
    with open(path, "rb") as fh:
        blob = fh.read()
    if blob[:6] != MAGIC:
        raise PkgError("not an .ezpkg file")
    flags, _, count = struct.unpack_from("<BBH", blob, 6)
    if flags != 0:
        raise PkgError("unsupported flags")
    pos, out = 10, []
    for _ in range(count):
        nl = blob[pos]
        name = blob[pos + 1:pos + 1 + nl].decode("ascii")
        method, size, stored = struct.unpack_from("<BII", blob, pos + 1 + nl)
        pos += 1 + nl + 9
        data = blob[pos:pos + stored]
        pos += stored
        if method == 1:
            data = zlib.decompress(data)
        if len(data) != size:
            raise PkgError(f"size mismatch in {name}")
        out.append((name, method, size, data))
    if pos != len(blob):
        raise PkgError("trailing bytes")
    return out


def inspect(path):
    entries = read_pkg(path)
    manifest = json.loads(entries[0][3])
    print(json.dumps({k: v for k, v in manifest.items() if k != "files"}, indent=2))
    hashes = {f["path"]: f["sha256"] for f in manifest["files"]}
    for name, method, size, data in entries:
        status = ""
        if name in hashes:
            status = "ok" if hashlib.sha256(data).hexdigest() == hashes[name] else "HASH MISMATCH"
        print(f"  {name:40s} {'zlib' if method else 'raw ':4s} {size:8d}  {status}")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build", help="build a package directory into an .ezpkg")
    b.add_argument("pkg_dir")
    b.add_argument("-o", "--output")
    b.add_argument("--sign", action="store_true", help="sign with $STORE_SIGNING_PRIVKEY")
    b.add_argument("--no-compress", action="store_true", help="store every entry raw")
    i = sub.add_parser("inspect", help="list an .ezpkg's manifest and entries")
    i.add_argument("path")
    args = ap.parse_args(argv)
    try:
        if args.cmd == "build":
            out, index_entry = build(args.pkg_dir, args.output, args.sign, not args.no_compress)
            sys.stderr.write(f"wrote {out} ({index_entry['size']} bytes)\n")
            print(json.dumps(index_entry, indent=2))
        else:
            inspect(args.path)
    except (PkgError, OSError, ValueError) as e:
        sys.stderr.write(f"error: {e}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
