#!/usr/bin/env python3
"""Admin CLI for ezOS home nodes (issue #185) over the LAN.

Speaks the admin protocol of src/home/admin_proto.h on UDP port 5002.
The tool has its own Ed25519 key (a "PC admin" key). Pair it with a node
like a T-Deck: run `pair`, compare the 6-digit code with the node's
OLED / serial, and press PRG on the node (or type `pair ok` on its UART).
An unpaired node makes the first key it accepts its owner; later keys
become admins. A node may have several owners. Owner-only commands:
  admin add <64 hex pubkey> [owner|admin]   add a key (default admin)
  admin role <16 hex id> owner|admin        promote or demote a key
  admin del <16 hex id>                     remove a key
  admin primary <16 hex id>                 choose the primary owner, whose
                                            DMs the mailbox stores (clears it)
The last owner can't be removed or demoted. `admins` (any admin) lists
the keys as primary:<id> owner:<id> admin:<id>. Only the primary owner
may send contacts / away / back / ack; any owner may collect.

Examples:
  ezhome.py keygen
  ezhome.py pubkey
  ezhome.py discover
  ezhome.py pair --host 192.168.1.50
  ezhome.py status --host 192.168.1.50
  ezhome.py cmd --host 192.168.1.50 txpower 17
  ezhome.py cmd --host 192.168.1.50 repeat off
  ezhome.py cmd --host 192.168.1.50 region            (list; any admin)
  ezhome.py cmd --host 192.168.1.50 region put be     (owner: put, remove,
      allowf, denyf, default; `region watch <name>` recognises a region in
      the log without forwarding it)
  ezhome.py cmd --host 192.168.1.50 admins
  ezhome.py cmd --host 192.168.1.50 admin role 374d624ec4c0edf2 owner
  ezhome.py collect --host 192.168.1.50 [--ack]

Requires: pip install cryptography
"""

import argparse
import hashlib
import json
import os
import socket
import struct
import sys
import time

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives import serialization

PORT = 5002
MAGIC = b"EA\x01"
T_INFO_REQ, T_INFO_RESP, T_REQ, T_RESP, T_PAIR_REQ = 1, 2, 3, 4, 5
ST_NAMES = {0: "ok", 1: "error", 2: "replay", 3: "pending", 4: "denied"}
DEFAULT_KEY = os.path.join(os.path.expanduser("~"), ".config", "ezhome", "key.json")
P = 2**255 - 19


# --- keys -------------------------------------------------------------------

class Key:
    def __init__(self, path):
        self.path = path
        with open(path) as f:
            data = json.load(f)
        self.seed = bytes.fromhex(data["seed"])
        self.counter = int(data.get("counter", 0))
        sk = Ed25519PrivateKey.from_private_bytes(self.seed)
        self.pub = sk.public_key().public_bytes(serialization.Encoding.Raw,
                                                serialization.PublicFormat.Raw)

    def next_counter(self, at_least=0):
        self.counter = max(self.counter + 1, int(time.time() * 1000), at_least)
        self._save()
        return self.counter

    def _save(self):
        tmp = self.path + ".tmp"
        with open(tmp, "w") as f:
            json.dump({"seed": self.seed.hex(), "counter": self.counter}, f)
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.path)

    def shared_key(self, node_pub):
        """MeshCore ECDH (Identity::calcSharedSecret) -> admin AES key."""
        h = hashlib.sha512(self.seed).digest()
        scalar = bytearray(h[:32])
        scalar[0] &= 0xF8
        scalar[31] &= 0x7F
        scalar[31] |= 0x40
        y = int.from_bytes(node_pub, "little") & ((1 << 255) - 1)
        u = (1 + y) * pow(1 - y, P - 2, P) % P
        shared = X25519PrivateKey.from_private_bytes(bytes(scalar)).exchange(
            X25519PublicKey.from_public_bytes(u.to_bytes(32, "little")))
        return hashlib.sha256(b"ezhome-admin-v1" + shared).digest()[:16]


def keygen(path, force):
    if os.path.exists(path) and not force:
        sys.exit(f"{path} exists (use --force to replace it)")
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    seed = os.urandom(32)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump({"seed": seed.hex(), "counter": 0}, f)
    print(f"wrote {path}")
    print("pubkey", Key(path).pub.hex())


# --- frames -----------------------------------------------------------------

def info_req():
    return MAGIC + bytes([T_INFO_REQ])


def parse_info(buf):
    if len(buf) < 38 or buf[:3] != MAGIC or buf[3] != T_INFO_RESP:
        return None
    pub, flags, nl = buf[4:36], buf[36], buf[37]
    name = buf[38:38 + nl].decode("ascii", "replace")
    return {"pub": pub, "name": name, "paired": bool(flags & 1),
            "pair_window": bool(flags & 2), "repeat": bool(flags & 4),
            "away": bool(flags & 8)}


def seal_request(key, aes, node_pub, counter, text, pair=False):
    nonce = os.urandom(12)
    if pair:
        aad = MAGIC + bytes([T_PAIR_REQ]) + node_pub[:4] + key.pub + struct.pack("<Q", counter)
    else:
        aad = MAGIC + bytes([T_REQ]) + node_pub[:4] + key.pub[:8] + struct.pack("<Q", counter)
    return aad + nonce + AESGCM(aes).encrypt(nonce, text.encode(), aad)


def open_response(key, aes, node_pub, buf):
    if len(buf) < 52 or buf[:3] != MAGIC or buf[3] != T_RESP:
        return None
    if buf[4:12] != key.pub[:8] or buf[12:16] != node_pub[:4]:
        return None
    counter = struct.unpack("<Q", buf[16:24])[0]
    aad, nonce = buf[:24], buf[24:36]
    try:
        plain = AESGCM(aes).decrypt(nonce, buf[36:], aad)
    except Exception:
        return None
    return counter, plain[0], plain[1:]


# --- transport --------------------------------------------------------------

def udp(timeout):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    s.settimeout(timeout)
    return s


def discover(host, timeout):
    s = udp(0.3)
    s.sendto(info_req(), (host or "255.255.255.255", PORT))
    found = {}
    end = time.time() + timeout
    while time.time() < end:
        try:
            buf, addr = s.recvfrom(2048)
        except socket.timeout:
            continue
        info = parse_info(buf)
        if info:
            info["ip"] = addr[0]
            found[info["pub"]] = info
    return list(found.values())


def node_info(host):
    nodes = discover(host, 1.5)
    if not nodes:
        sys.exit(f"no home node answered at {host}:{PORT}")
    return nodes[0]


def request(key, host, text, pair=False, node=None, retries=3):
    node = node or node_info(host)
    aes = key.shared_key(node["pub"])
    s = udp(1.5)
    at_least = 0
    for _ in range(retries + 1):
        counter = key.next_counter(at_least)
        s.sendto(seal_request(key, aes, node["pub"], counter, text, pair), (host, PORT))
        try:
            while True:
                buf, _ = s.recvfrom(2048)
                r = open_response(key, aes, node["pub"], buf)
                if r and r[0] == counter:
                    break
        except socket.timeout:
            continue
        _, status, body = r
        if status == 2 and len(body) == 8:
            at_least = struct.unpack("<Q", body)[0] + 1  # resync the counter
            continue
        return status, body
    sys.exit("no response (is this key paired with the node?)")


# --- commands ---------------------------------------------------------------

def print_text(status, body):
    print(f"{ST_NAMES.get(status, status)}: {body.decode('ascii', 'replace')}")
    return 0 if status == 0 else 1


def confirm_code(node_pub, admin_pub, node_nonce, client_nonce):
    h = hashlib.sha256(b"ezhome-pair-v2" + node_pub + admin_pub + node_nonce + client_nonce).digest()
    return "%06d" % (int.from_bytes(h[:4], "big") % 1000000)


def cmd_pair(key, host, wait):
    """Commit-then-reveal pairing (see src/home/admin_proto.h)."""
    node = node_info(host)
    print(f"node {node['name']} {node['pub'].hex()}")
    end = time.time() + wait
    nc = os.urandom(16)
    commit = hashlib.sha256(b"ezhome-pair-c1" + nc).digest()
    status, body = request(key, host, "pair c " + commit.hex(), pair=True, node=node)
    if status == 0:
        print("paired:", body.decode())
        return 0
    if status != 3 or not body.startswith(b"n "):
        return print_text(status, body)
    nn = bytes.fromhex(body[2:].decode())
    mine = confirm_code(node["pub"], key.pub, nn, nc)
    print(f"confirm code {mine} -- check the node's screen shows the same code and press PRG"
          " (or `pair ok` on its UART)")
    while time.time() < end:
        status, body = request(key, host, "pair r " + nc.hex(), pair=True, node=node)
        if status == 0:
            print("paired:", body.decode())
            return 0
        if status != 3:
            return print_text(status, body)
        if body.decode("ascii", "replace") != mine:
            print(f"the node reports code {body.decode('ascii', 'replace')}, not {mine}:"
                  " do NOT accept it on the node")
            return 1
        time.sleep(2)
    print("timed out waiting for confirmation")
    return 1


def parse_collect(body):
    remaining, n = struct.unpack("<HB", body[:3])
    entries, o = [], 3
    for _ in range(n):
        eid = body[o:o + 4].hex()
        age = struct.unpack("<I", body[o + 4:o + 8])[0]
        ln = body[o + 8]
        entries.append((eid, age, body[o + 9:o + 9 + ln]))
        o += 9 + ln
    return remaining, entries


def cmd_collect(key, host, ack):
    status, body = request(key, host, "collect 32")
    if status != 0:
        return print_text(status, body)
    remaining, entries = parse_collect(body)
    for eid, age, raw in entries:
        age_s = "?" if age == 0xFFFFFFFF else f"{age}s"
        print(f"{eid} age={age_s} raw={raw.hex()}")
    print(f"{len(entries)} shown, {remaining} more")
    if ack and entries:
        return print_text(*request(key, host, "ack " + " ".join(e[0] for e in entries)))
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--key", default=DEFAULT_KEY, help=f"key file (default {DEFAULT_KEY})")
    sub = ap.add_subparsers(dest="op", required=True)
    g = sub.add_parser("keygen", help="create a new admin key file")
    g.add_argument("--force", action="store_true")
    sub.add_parser("pubkey", help="print this tool's public key")
    d = sub.add_parser("discover", help="find home nodes on the LAN (UDP broadcast)")
    d.add_argument("--host", help="ask one address instead of broadcasting")
    d.add_argument("--timeout", type=float, default=2.0)
    p = sub.add_parser("pair", help="pair this key with a node")
    p.add_argument("--host", required=True)
    p.add_argument("--wait", type=float, default=120)
    s = sub.add_parser("status", help="show node status")
    s.add_argument("--host", required=True)
    c = sub.add_parser("cmd", help="send any admin command line (e.g. status, region, loc, loc clear, loc 52.34 4.97, power, power keepalive off|on|<period_s> [<burst_ms>], power stats, power sleep on|off, power wifips min|max, power wifi on|off|auto <pct>|night <HH-HH>, power tz <POSIX TZ>, admins, admin role <id> owner|admin)")
    c.add_argument("--host", required=True)
    c.add_argument("words", nargs="+")
    k = sub.add_parser("collect", help="list stored mailbox packets")
    k.add_argument("--host", required=True)
    k.add_argument("--ack", action="store_true", help="delete them after listing")
    a = ap.parse_args()

    if a.op == "keygen":
        return keygen(a.key, a.force)
    if a.op == "discover":
        for n in discover(a.host, a.timeout):
            flags = [f for f in ("paired", "pair_window", "repeat", "away") if n[f]]
            print(f"{n['ip']:15} {n['name']:16} {n['pub'].hex()[:16]} {' '.join(flags)}")
        return 0
    if not os.path.exists(a.key):
        sys.exit(f"no key file at {a.key}; run `ezhome.py keygen` first")
    key = Key(a.key)
    if a.op == "pubkey":
        print(key.pub.hex())
        return 0
    if a.op == "pair":
        return cmd_pair(key, a.host, a.wait)
    if a.op == "status":
        return print_text(*request(key, a.host, "status"))
    if a.op == "cmd":
        return print_text(*request(key, a.host, " ".join(a.words)))
    if a.op == "collect":
        return cmd_collect(key, a.host, a.ack)
    return 1


if __name__ == "__main__":
    sys.exit(main() or 0)
