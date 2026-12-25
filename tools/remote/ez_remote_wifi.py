"""WiFi transport for ez_remote.py (issue #320).

Speaks the sealed record protocol in src/remote/wifi_proto.h and exposes a
pyserial-like object (read / write / flush / reset_*_buffer / timeout), so
EzRemote and the pytest harness run unchanged over TCP.

Key file: ~/.config/ezremote/key.json, {"seed": <32-byte Ed25519 seed hex>},
created by `ez_remote.py --keygen` or on first `--pair`. The device stores
the public key when the user accepts the pairing on the device.

Needs the `cryptography` package.
"""

from __future__ import annotations

import hashlib
import json
import os
import socket
import struct
import time

try:  # Only the WiFi path needs it; USB users can do without.
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
    from cryptography.hazmat.primitives.asymmetric.x25519 import (X25519PrivateKey,
                                                                  X25519PublicKey)
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
except ImportError:  # pragma: no cover
    serialization = None

PORT = 5003
MAGIC = b"ER\x01"
T_HELLO_C, T_HELLO_S = 1, 2
MODE_SESSION, MODE_PAIR = 0, 1
MAX_PLAIN = 4096
TAG = 16
DEFAULT_KEY = os.path.join(os.path.expanduser("~"), ".config", "ezremote", "key.json")
_P = 2**255 - 19


class WifiError(RuntimeError):
    pass


# --- keys -------------------------------------------------------------------

def keygen(path=DEFAULT_KEY, force=False):
    """Create a new host key file (mode 0600). Returns the public key."""
    if os.path.exists(path) and not force:
        raise FileExistsError(f"{path} exists")
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump({"seed": os.urandom(32).hex()}, f)
    return HostKey(path).pub


class HostKey:
    def __init__(self, path=DEFAULT_KEY):
        if serialization is None:
            raise WifiError("WiFi remote needs the cryptography package: "
                            "pip install cryptography")
        with open(path) as f:
            self.seed = bytes.fromhex(json.load(f)["seed"])
        sk = Ed25519PrivateKey.from_private_bytes(self.seed)
        self.pub = sk.public_key().public_bytes(serialization.Encoding.Raw,
                                                serialization.PublicFormat.Raw)

    def shared(self, dev_pub):
        """MeshCore ECDH (Identity::calcSharedSecret) with the device key."""
        h = hashlib.sha512(self.seed).digest()
        scalar = bytearray(h[:32])
        scalar[0] &= 0xF8
        scalar[31] &= 0x7F
        scalar[31] |= 0x40
        y = int.from_bytes(dev_pub, "little") & ((1 << 255) - 1)
        u = (1 + y) * pow(1 - y, _P - 2, _P) % _P
        return X25519PrivateKey.from_private_bytes(bytes(scalar)).exchange(
            X25519PublicKey.from_public_bytes(u.to_bytes(32, "little")))


# --- protocol pieces (mirrors wifi_proto.cpp) --------------------------------

def derive_keys(shared, host_pub, dev_pub, cn, sn):
    h = hashlib.sha256(b"ezremote-v1" + shared + host_pub + dev_pub + cn + sn).digest()
    return h[:16], h[16:]


def pair_commit(reveal):
    return hashlib.sha256(b"ezremote-pair-c1" + reveal).digest()[:16]


def confirm_code(dev_pub, host_pub, server_nonce, reveal):
    h = hashlib.sha256(b"ezremote-pair-v2" + dev_pub + host_pub + server_nonce + reveal).digest()
    return int.from_bytes(h[:4], "big") % 1000000


class Channel:
    """One direction of the sealed record layer."""

    def __init__(self, key, c2s):
        self.aes = AESGCM(key)
        self.dir = b"C2S\x00" if c2s else b"S2C\x00"
        self.ctr = 0

    def _nonce(self):
        return self.dir + struct.pack("<Q", self.ctr)

    def seal(self, plain):
        body_len = len(plain) + TAG
        hdr = struct.pack("<H", body_len)
        rec = hdr + self.aes.encrypt(self._nonce(), plain, hdr)
        self.ctr += 1
        return rec

    def open(self, body):
        out = self.aes.decrypt(self._nonce(), body, struct.pack("<H", len(body)))
        self.ctr += 1
        return out


class WifiTransport:
    """pyserial-like byte stream over a sealed TCP session."""

    def __init__(self, host, port=PORT, timeout=5, key_path=DEFAULT_KEY, mode=MODE_SESSION):
        self.timeout = timeout
        self.key = HostKey(key_path)
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self._buf = bytearray()
        self.is_open = True
        # Pair mode sends a commitment to a held-back reveal as the client
        # nonce (see wifi_proto.h); session mode sends plain random bytes.
        self._reveal = os.urandom(16) if mode == MODE_PAIR else None
        cn = pair_commit(self._reveal) if self._reveal else os.urandom(16)
        self._send_record(MAGIC + bytes([T_HELLO_C, mode]) + self.key.pub + cn)
        try:
            body = self._recv_record()
        except (ConnectionError, TimeoutError, socket.timeout) as e:
            self.close()
            raise WifiError("device closed the connection: not paired, pairing not "
                            "open, or remote control off") from e
        if len(body) != 52 or body[:4] != MAGIC + bytes([T_HELLO_S]):
            self.close()
            raise WifiError("unexpected handshake reply")
        self.dev_pub, sn = body[4:36], body[36:52]
        self._server_nonce = sn
        c2s, s2c = derive_keys(self.key.shared(self.dev_pub), self.key.pub,
                               self.dev_pub, cn, sn)
        self.tx = Channel(c2s, True)
        self.rx = Channel(s2c, False)

    # -- framing --
    def _recv_exact(self, n):
        out = bytearray()
        while len(out) < n:
            chunk = self.sock.recv(n - len(out))
            if not chunk:
                raise ConnectionError("connection closed")
            out.extend(chunk)
        return bytes(out)

    def _recv_record(self):
        self.sock.settimeout(self.timeout)
        (n,) = struct.unpack("<H", self._recv_exact(2))
        return self._recv_exact(n)

    def _send_record(self, body):
        self.sock.sendall(struct.pack("<H", len(body)) + body)

    # -- pyserial surface --
    def write(self, data):
        data = bytes(data)
        for i in range(0, len(data), MAX_PLAIN):
            self.sock.sendall(self.tx.seal(data[i:i + MAX_PLAIN]))
        return len(data)

    def read(self, n=1):
        deadline = time.monotonic() + (self.timeout or 0)
        while len(self._buf) < n:
            left = deadline - time.monotonic()
            if left <= 0:
                break
            self.sock.settimeout(left)
            try:
                (blen,) = struct.unpack("<H", self._recv_exact(2))
                body = self._recv_exact(blen)
            except (socket.timeout, TimeoutError):
                break
            self._buf.extend(self.rx.open(body))
        out = bytes(self._buf[:n])
        del self._buf[:n]
        return out

    def flush(self):
        pass

    def reset_input_buffer(self):
        # Responses never arrive unasked over WiFi (no log noise), so only
        # already-decrypted leftovers are dropped.
        self._buf.clear()

    def reset_output_buffer(self):
        pass

    def close(self):
        if self.is_open:
            self.is_open = False
            self.sock.close()

    # -- pairing --
    def pair(self, wait=120, on_code=None):
        """Ask the device to store this host key. Returns True when accepted."""
        if self._reveal is None:
            raise WifiError("connect in pair mode to pair")
        self.write(b"PAIR" + self._reveal)
        code = confirm_code(self.dev_pub, self.key.pub, self._server_nonce, self._reveal)
        if on_code:
            on_code(f"{code:06d}")
        self.timeout = wait
        reply = self.read(2)
        return reply == b"OK"


def is_address(port):
    """True if `port` names a WiFi target: tcp:HOST[:PORT] or a bare IPv4."""
    if port.startswith("tcp:"):
        return True
    parts = port.split(".")
    return len(parts) == 4 and all(p.isdigit() for p in parts)


def split_address(port):
    if port.startswith("tcp:"):
        port = port[4:]
    host, _, p = port.partition(":")
    return host, int(p) if p else PORT
