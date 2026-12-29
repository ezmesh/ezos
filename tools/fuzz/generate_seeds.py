#!/usr/bin/env python3
"""Deterministic wire-format seeds; run from any directory. See CLAUDE.md."""
from pathlib import Path
import struct
root = Path(__file__).parent / 'corpus'
def seed(target, name, data):
    d = root / target
    d.mkdir(parents=True, exist_ok=True)
    (d / name).write_bytes(data)
for width in (1, 2, 3):
    seed('packet', f'path{width}', bytes([0x11, ((width-1)<<6)|2]) + bytes(range(width*2)) + bytes(100) + b'\x81Node')
seed('packet', 'transport', bytes([0, 1, 2, 3, 4, 0]))
seed('packet', 'direct', b'\x0e\x00abcd')
seed('packet', 'max_hops', b'\x01\x3f' + b'\x01'*63)
seed('advert', 'name', b'\x81Node')
seed('advert', 'location_features', b'\xf2' + struct.pack('<iiHH', 52500000, 4900000, 1, 2) + b'Repeater')
seed('advert', 'sensor', b'\x04')
seed('node_store', 'empty', b'EZNS' + struct.pack('<HH', 1, 0))
for flags in range(4):
    blob = b'EZNS' + struct.pack('<HH', 1, 1)
    blob += struct.pack('<BBBBII', 42, 1, flags, 4, 1700000000, 0)
    if flags & 1: blob += bytes(range(32))
    if flags & 2: blob += struct.pack('<ff', 52.5, 4.9)
    seed('node_store', f'flags{flags}', blob + b'Node')
seed('remote', 'ping', b'\x01\x00\x00')
seed('remote', 'key_and_ping', b'\x03\x02\x00a\x00\x01\x00\x00')
seed('remote', 'max_payload', b'\x07\x00\x40' + b'a'*16384)
seed('remote', 'oversize', b'\x07\x01\x40')
# remote_wifi: [chunk size][record stream]; first record is a HELLO.
hello = struct.pack('<H', 53) + b'ER\x01\x01\x00' + bytes(range(32)) + bytes(16)
sealed = struct.pack('<H', 19) + b'abc' + bytes(16)
seed('remote_wifi', 'hello_sealed', b'\x07' + hello + sealed)
seed('remote_wifi', 'hosts_blob', b'\x40' + b'\x01' + bytes(range(32)))
seed('remote_wifi', 'max_record', b'\xff' + struct.pack('<H', 4112) + bytes(4112))
seed('remote_wifi', 'zero_len', b'\x01\x00\x00')
seed('rle', 'literal', b'abc\xff')
seed('rle', 'runs', b'\xff\xff\x01\xff\x00\x02\xff\x03\xff')
seed('rle', 'tile', b'\xff\xff\x00'*96 + b'\xff\x60\x00')
# lua_bindings: inputs are an op stream (function index, argument count,
# typed arguments). Which binding an index selects depends on table iteration
# order, so these seeds are just structured starting points (JSON text,
# base64 text, zlib stream) for the mutator.
import random, zlib
rng = random.Random(1)
seed('lua_bindings', 'json_text', b'\x00\x01\x05\x40' + b'{"a":[1,2,{"b":null}],"c":"x"}')
seed('lua_bindings', 'base64_text', b'\x01\x01\x05\x10' + b'SGVsbG8sIFdvcmxkIQ==')
seed('lua_bindings', 'zlib_stream', b'\x02\x02\x05\x20' + zlib.compress(b'a' * 64) + b'\x03\x00\x00\x40')
for n in range(4):
    seed('lua_bindings', f'random{n}', bytes(rng.randrange(256) for _ in range(96)))
seed('datagram', 'envelope', bytes([0x12, 0x34, 0xAA, 0xBB]) + bytes(32))
seed('datagram', 'ez_req', struct.pack('<I', 1700000000) + bytes([0xE0, 7]) + b'\x01PING\x00\x01' + bytes(9))
seed('datagram', 'ez_resp', struct.pack('<I', 1700000000) + bytes([4]) + b'\x01\x02\x03\x04' + bytes(7))
seed('datagram', 'caps', bytes([1]) + struct.pack('<I', 3) + bytes([5]) + b'1.2.3')
for name, text in {
    'ascii': 'hello world',
    'mixed': 'ok \U0001F44D thanks \u2764\uFE0F!',
    'zwj': '\U0001F468\u200D\U0001F469\u200D\U0001F467 family',
    'skin': '\U0001F44B\U0001F3FD hi',
    'flag': '\U0001F1F3\U0001F1F1 \U0001F1FA',
    'keycap': '1\uFE0F\u20E3 #\uFE0F\u20E3',
    'only': '\U0001F602\U0001F602 \U0001F525',
    'unknown': '\U0001FAF8 \U0001F0CF',
    'arrows': 'a \u2192 b \u2190',
}.items():
    seed('emoji_text', name, text.encode())
seed('emoji_text', 'invalid', b'\xf0\x9f\x98 \xed\xa0\x80 \xc0\xaf \xf4\x90\x80\x80 \xff')
seed('node_store', 'emoji_name', b'EZNS' + struct.pack('<HH', 1, 1) + bytes([1, 1, 0, 8]) + struct.pack('<II', 1, 2) + 'N\U0001F44Dde'.encode() + b'\xf0\x9f')
# Meshtastic: 16-byte radio header, then protobuf Data
# (field 1 portnum, field 2 payload). Port 1 = text, 3 = position, 4 = user.
mt_hdr = struct.pack('<III', 0xFFFFFFFF, 0x12345678, 0x0BADF00D) + bytes([0x63, 0x08, 0, 0x78])
def mt_data(port, payload):
    return bytes([0x08, port, 0x12, len(payload)]) + payload
seed('meshtastic', 'text', mt_hdr + mt_data(1, b'hello'))
seed('meshtastic', 'position', mt_hdr + mt_data(3, b'\x0d' + struct.pack('<i', 525000000) + b'\x15' + struct.pack('<i', 49000000)))
seed('meshtastic', 'user', mt_hdr + mt_data(4, b'\x0a\x09!12345678\x12\x04Node\x1a\x02ND'))
seed('meshtastic', 'data_only', mt_data(1, b'hi'))
