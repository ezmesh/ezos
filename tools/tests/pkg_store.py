"""Host test for the package store tooling (issue #206 phase 2).

Builds the repository's packages with tools/pkg/build_pkg.py, signs them
and the index with a throwaway key (tools/pkg/store.py), and checks that
tools/pkg/verify_store.py accepts the result and rejects tampering,
a wrong key or channel, a revoked listing and a missing signature.

    python3 tools/tests/pkg_store.py
"""

import base64
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "tools", "pkg"))
import verify_store  # noqa: E402

from nacl.signing import SigningKey  # noqa: E402

BASE = "https://ezme.sh/packages/test"


def run(*args, env=None):
    return subprocess.run([sys.executable, *args], cwd=ROOT, env=env,
                          capture_output=True, text=True)


class StoreTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp()
        seed = os.urandom(32)
        cls.pub = SigningKey(seed).verify_key.encode()
        cls.env = dict(os.environ, STORE_SIGNING_PRIVKEY=base64.b64encode(seed).decode())
        cls.inputs = []
        for pid in sorted(os.listdir(os.path.join(ROOT, "packages"))):
            if not os.path.isfile(os.path.join(ROOT, "packages", pid, "manifest.json")):
                continue
            out = os.path.join(cls.tmp, pid + ".ezpkg")
            r = run("tools/pkg/build_pkg.py", "build", f"packages/{pid}", "-o", out)
            assert r.returncode == 0, r.stderr
            cls.inputs.append(out)
        cls.manifest = os.path.join(cls.tmp, "manifest.json")
        with open(cls.manifest, "w") as fh:
            json.dump({"tag": "rolling-test", "packages": {}}, fh)
        with open(os.path.join(cls.tmp, "revoked.json"), "w") as fh:
            json.dump({"revoked": [{"id": "wasteland", "version": "0.9.0", "reason": "crash"}]}, fh)
        r = run("tools/pkg/store.py", "publish", "--channel", "test", "--base-url", BASE,
                "--out", os.path.join(cls.tmp, "store"), "--replace-inputs",
                "--manifest", cls.manifest, "--revoked", os.path.join(cls.tmp, "revoked.json"),
                *cls.inputs, env=cls.env)
        assert r.returncode == 0, r.stderr
        cls.store = os.path.join(cls.tmp, "store")

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp)

    def copy(self):
        d = tempfile.mkdtemp(dir=self.tmp)
        for f in os.listdir(self.store):
            shutil.copy(os.path.join(self.store, f), d)
        return d

    def verify(self, d, channel="test", pub=None):
        return verify_store.verify(d, channel, pub or self.pub, BASE)

    def test_valid_store_verifies(self):
        doc, files = self.verify(self.store)
        self.assertEqual(doc["channel"], "test")
        self.assertEqual(len(files), len(self.inputs))
        self.assertEqual(doc["revoked"][0]["id"], "wasteland")
        for e in doc["packages"]:
            self.assertTrue(e["url"].startswith(BASE + "/" + e["id"] + "-"))

    def test_cli_and_stage(self):
        stage = os.path.join(self.tmp, "stage")
        r = run("tools/pkg/verify_store.py", self.store, "--channel", "test",
                "--pubkey", self.pub.hex(), "--base-url", BASE, "--stage", stage)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("index.json.sig", os.listdir(stage))

    def test_wrong_key_rejected(self):
        with self.assertRaisesRegex(verify_store.Invalid, "does not verify"):
            self.verify(self.store, pub=SigningKey.generate().verify_key.encode())

    def test_wrong_channel_rejected(self):
        with self.assertRaisesRegex(verify_store.Invalid, "channel"):
            self.verify(self.store, channel="main")

    def test_tampered_index_rejected(self):
        d = self.copy()
        p = os.path.join(d, "index.json")
        data = open(p, "rb").read().replace(b'"api":1', b'"api":2', 1)
        open(p, "wb").write(data)
        with self.assertRaisesRegex(verify_store.Invalid, "does not verify"):
            self.verify(d)

    def test_tampered_archive_rejected(self):
        d = self.copy()
        name = next(f for f in os.listdir(d) if f.endswith(".ezpkg"))
        p = os.path.join(d, name)
        data = bytearray(open(p, "rb").read())
        data[-1] ^= 1
        open(p, "wb").write(bytes(data))
        with self.assertRaisesRegex(verify_store.Invalid, "sha256"):
            self.verify(d)

    def test_unsigned_archive_rejected(self):
        # Re-sign an index that points at an unsigned archive: the index
        # is valid, the archive's missing manifest.sig is not.
        d = self.copy()
        unsigned = os.path.join(d, "u.ezpkg")
        r = run("tools/pkg/build_pkg.py", "build", "packages/wasteland", "-o", unsigned)
        self.assertEqual(r.returncode, 0, r.stderr)
        doc = json.load(open(os.path.join(d, "index.json")))
        import hashlib
        blob = open(unsigned, "rb").read()
        for e in doc["packages"]:
            if e["id"] == "wasteland":
                e.update(url=BASE + "/u.ezpkg", size=len(blob),
                         sha256=hashlib.sha256(blob).hexdigest())
        raw = json.dumps(doc).encode()
        open(os.path.join(d, "index.json"), "wb").write(raw)
        seed = base64.b64decode(self.env["STORE_SIGNING_PRIVKEY"])
        open(os.path.join(d, "index.json.sig"), "wb").write(SigningKey(seed).sign(raw).signature)
        with self.assertRaisesRegex(verify_store.Invalid, "manifest.sig"):
            self.verify(d)

    def test_listed_and_revoked_rejected(self):
        d = self.copy()
        doc = json.load(open(os.path.join(d, "index.json")))
        e = doc["packages"][0]
        doc["revoked"].append({"id": e["id"], "version": e["version"]})
        raw = json.dumps(doc).encode()
        open(os.path.join(d, "index.json"), "wb").write(raw)
        seed = base64.b64decode(self.env["STORE_SIGNING_PRIVKEY"])
        open(os.path.join(d, "index.json.sig"), "wb").write(SigningKey(seed).sign(raw).signature)
        with self.assertRaisesRegex(verify_store.Invalid, "revoked"):
            self.verify(d)

    def test_inputs_replaced_and_manifest_updated(self):
        import hashlib
        m = json.load(open(self.manifest))
        for p in self.inputs:
            pid = os.path.basename(p)[:-len(".ezpkg")]
            self.assertEqual(m["packages"][pid], hashlib.sha256(open(p, "rb").read()).hexdigest())
            self.assertIn(b"manifest.sig", open(p, "rb").read(400))

    def test_revoked_current_version_left_out_of_index(self):
        m = json.load(open(os.path.join(ROOT, "packages", "shooter", "manifest.json")))
        rev = os.path.join(self.tmp, "rev2.json")
        json.dump([{"id": "shooter", "version": m["version"]}], open(rev, "w"))
        out = os.path.join(self.tmp, "store2")
        r = run("tools/pkg/store.py", "publish", "--channel", "test", "--base-url", BASE,
                "--out", out, "--revoked", rev, *self.inputs, env=self.env)
        self.assertEqual(r.returncode, 0, r.stderr)
        doc, _ = self.verify(out)
        self.assertNotIn("shooter", [e["id"] for e in doc["packages"]])
        self.assertEqual(doc["revoked"][0]["id"], "shooter")

    def test_embedded_pubkey_matches_lua_constant(self):
        lua = open(os.path.join(ROOT, "lua", "services", "packages.lua")).read()
        self.assertIn('M.STORE_PUBKEY_HEX = "%s"' % verify_store.embedded_pubkey().hex(), lua)
        ts = open(os.path.join(ROOT, "console", "src", "flash", "manifest.ts")).read()
        self.assertIn(verify_store.embedded_pubkey().hex(), ts)


if __name__ == "__main__":
    unittest.main()
