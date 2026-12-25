"""Host test for ez_remote.py response framing and request chunking.

Covers framed responses with log noise around them (issue #460), the
fallback to legacy framing when the firmware answers "Unknown command",
and splitting writes larger than one request into WRITE_FILE + WRITE_AT
(issue #451). Runs against a fake serial port, no device needed.
"""
import binascii
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "remote"))
from ez_remote import EzRemote  # noqa: E402


class FakeSerial:
    def __init__(self, responder):
        self.rx = bytearray()
        self.sent = []
        self.responder = responder
        self.timeout = 5

    def reset_input_buffer(self):
        self.rx.clear()

    def write(self, data):
        self.sent.append(bytes(data))

    def flush(self):
        req = b"".join(self.sent[-1:])
        self.rx += self.responder(req)

    def read(self, n):
        out = bytes(self.rx[:n])
        del self.rx[:n]
        return out


def framed(status, data):
    body = bytes([status]) + struct.pack("<I", len(data)) + data
    crc = binascii.crc_hqx(body, 0xFFFF)
    return b"\xEB\x90" + body + struct.pack("<H", crc)


def legacy(status, data):
    return bytes([status]) + struct.pack("<I", len(data)) + data


def make(responder, use_framing):
    r = EzRemote.__new__(EzRemote)
    r.ser = FakeSerial(responder)
    r.framed = use_framing
    return r


# Framed response survives noise that looks like a legacy header.
noise = b"#LOG#[x] hi\n\x00\x05\x00\x00\x00junk\x01\x02"
r = make(lambda req: noise + framed(0, b"PONG") + b"#LOG#[y] after\n", True)
assert r.ping()
assert r.ser.sent[-1][0] == 0x81, r.ser.sent

# CRC mismatch is reported, not returned as data.
bad = bytearray(framed(0, b"PONG"))
bad[-1] ^= 0xFF
r = make(lambda req: bytes(bad), True)
try:
    r.ping()
    raise AssertionError("CRC mismatch not detected")
except IOError:
    pass


# Old firmware: framed command is unknown, tool falls back and resends.
def old_fw(req):
    if req[0] & 0x80:
        return legacy(1, b"Unknown command")
    return legacy(0, b"PONG")


r = make(old_fw, True)
assert r.ping()
assert r.framed is False
assert [s[0] for s in r.ser.sent] == [0x81, 0x01]

# Large write: one WRITE_FILE plus WRITE_AT chunks, each within the cap.
writes = []


def fs_fw(req):
    cmd, ln = struct.unpack("<BH", req[:3])
    assert ln == len(req) - 3 and ln <= EzRemote.PAYLOAD_CAP
    p = req[3:]
    plen = struct.unpack("<H", p[:2])[0]
    rest = p[2 + plen:]
    if cmd & 0x7F == EzRemote.CMD_FILE_WRITE:
        writes.append((0, rest))
        n = len(rest)
    else:
        off = struct.unpack("<I", rest[:4])[0]
        writes.append((off, rest[4:]))
        n = len(rest) - 4
    return framed(0, str(n).encode())


r = make(fs_fw, True)
blob = bytes(range(256)) * 200  # 51200 bytes
assert r.file_write("/fs/t.bin", blob) == len(blob)
rebuilt = bytearray(len(blob))
for off, data in writes:
    rebuilt[off:off + len(data)] = data
assert bytes(rebuilt) == blob and len(writes) == 4, len(writes)

print("remote_framing: ok")
