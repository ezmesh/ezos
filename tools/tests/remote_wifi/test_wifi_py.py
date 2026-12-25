#!/usr/bin/env python3
"""Host test for tools/remote/ez_remote_wifi.py (issue #320).

Checks the known-answer vectors that test_remote_wifi.cpp checks against
the firmware code, then runs a full session against an in-process fake
device that speaks the device side of src/remote/wifi_proto.h: handshake,
a request / response round trip, a large response split over records,
replay and tamper rejection, and the silent close for an unknown key.
"""
import hashlib
import os
import socket
import struct
import sys
import tempfile
import threading

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "remote"))
import ez_remote_wifi as w  # noqa: E402
from ez_remote import EzRemote  # noqa: E402
from cryptography.hazmat.primitives import serialization  # noqa: E402
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey  # noqa: E402


def check(cond, what):
    if not cond:
        raise SystemExit(f"FAIL: {what}")


def known_answer():
    c2s, s2c = w.derive_keys(bytes(range(32)), b"\x11" * 32, b"\x22" * 32,
                             b"\x33" * 16, b"\x44" * 16)
    check(c2s.hex() == "ddc4b8c318adc8c6809693722fd7f2d2", "c2s key")
    check(s2c.hex() == "5b437a6dc6b822d43ca1809f82ad8b95", "s2c key")
    ch = w.Channel(c2s, True)
    check(ch.seal(b"\x01\x00\x00").hex() == "13000c15ba5f982bd5333a52323ead0aa7cea553fc", "rec 0")
    check(ch.seal(b"\x01\x00\x00").hex() == "1300db2d838a0a68d08d5ab24991571acd212f78bf", "rec 1")
    check(w.Channel(s2c, False).seal(b"PONG").hex()
          == "14007f51b4934b5f8a155e1ce66a982dd722b4af56c5", "s2c rec")
    check(w.pair_commit(b"\x55" * 16).hex() == "453a5aeb5167d3d240e06dee3b04ef12", "pair commit")
    check(w.confirm_code(b"\x22" * 32, b"\x11" * 32, b"\x44" * 16, b"\x55" * 16) == 528753,
          "confirm code")


class FakeDevice(threading.Thread):
    """Device side of one connection; answers PING and SCREENSHOT."""

    def __init__(self, paired_pub, seed=None):
        super().__init__(daemon=True)
        self.dev = w.HostKey.__new__(w.HostKey)
        self.dev.seed = seed or os.urandom(32)
        sk = Ed25519PrivateKey.from_private_bytes(self.dev.seed)
        self.dev.pub = sk.public_key().public_bytes(serialization.Encoding.Raw,
                                                    serialization.PublicFormat.Raw)
        self.paired = paired_pub
        self.srv = socket.socket()
        self.srv.bind(("127.0.0.1", 0))
        self.srv.listen(1)
        self.port = self.srv.getsockname()[1]
        self.result = None
        self.records = []

    def recv_rec(self, c):
        hdr = c.recv(2, socket.MSG_WAITALL)
        if len(hdr) < 2:
            return None
        (n,) = struct.unpack("<H", hdr)
        return c.recv(n, socket.MSG_WAITALL)

    def run(self):
        c, _ = self.srv.accept()
        hello = self.recv_rec(c)
        host_pub, cn = hello[5:37], hello[37:53]
        if host_pub != self.paired:
            c.close()  # silent, like the firmware
            self.result = "rejected"
            return
        sn = os.urandom(16)
        body = b"ER\x01\x02" + self.dev.pub + sn
        c.sendall(struct.pack("<H", len(body)) + body)
        c2s, s2c = w.derive_keys(self.dev.shared(host_pub), host_pub, self.dev.pub, cn, sn)
        rx, tx = w.Channel(c2s, True), w.Channel(s2c, False)
        buf = b""
        while True:
            rec = self.recv_rec(c)
            if rec is None:
                break
            self.records.append(rec)
            try:
                buf += rx.open(rec)
            except Exception:
                self.result = "bad record"
                c.close()
                return
            while len(buf) >= 3:
                cmd, n = buf[0], struct.unpack("<H", buf[1:3])[0]
                if len(buf) < 3 + n:
                    break
                buf = buf[3 + n:]
                data = b"PONG" if cmd == 1 else bytes(range(256)) * 900
                out = bytes([0]) + struct.pack("<I", len(data)) + data
                for i in range(0, len(out), w.MAX_PLAIN):
                    c.sendall(tx.seal(out[i:i + w.MAX_PLAIN]))
        self.result = "closed"


def session():
    with tempfile.TemporaryDirectory() as d:
        key = os.path.join(d, "key.json")
        pub = w.keygen(key)
        check(oct(os.stat(key).st_mode & 0o777) == "0o600", "key file mode")

        dev = FakeDevice(pub)
        dev.start()
        r = EzRemote(f"tcp:127.0.0.1:{dev.port}", timeout=5, key_path=key)
        check(r.ping(), "ping over WiFi")
        r.send_command(r.CMD_SCREENSHOT)
        status, data = r.read_response()
        check(status == 0 and data == bytes(range(256)) * 900, "large response")
        # Replay the first request record on a fresh channel position:
        # the fake device (like the firmware) must reject it.
        r.ser.sock.sendall(struct.pack("<H", len(dev.records[0])) + dev.records[0])
        r.close()
        dev.join(5)
        check(dev.result == "bad record", f"replay rejected (got {dev.result})")

        other = os.path.join(d, "other.json")
        w.keygen(other)
        dev2 = FakeDevice(pub)
        dev2.start()
        try:
            w.WifiTransport("127.0.0.1", dev2.port, timeout=2, key_path=other)
            check(False, "unknown key must not connect")
        except w.WifiError:
            pass
        dev2.join(5)
        check(dev2.result == "rejected", "unknown key closed silently")


known_answer()
session()
print("remote_wifi: all Python tests passed")
