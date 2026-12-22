"""Reference implementation of the Meshtastic LoRa wire format.

ezOS has no Meshtastic decoder in firmware. Its Meshtastic radio profile
hands every received frame to Lua on the `radio/raw_rx` bus, undecoded.
This module is the host-side reference for what a decoder has to do, and
`sniff.py` uses it to decode frames captured through the remote tool.
`tools/tests/meshtastic/test_mt_wire.py` pins it to known answers.

Written against meshtastic/firmware at eaaaa1b and meshtastic/protobufs
at 7369328. Each function names the upstream code it mirrors.

Not covered: PKI direct messages (Curve25519 + AES-CCM, header channel
byte 0) and AEAD channels (`use_aead`, AES-CCM with a 12-byte tag).
decode_frame() reports those as undecryptable.
"""

import base64
import struct

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

# src/mesh/Channels.h, `defaultpsk`. The 1-byte PSK "AQ==" (index 1) stands
# for this key; index N adds N-1 to the last byte (Channels::getKey).
DEFAULT_PSK = bytes.fromhex("d4f1bb3a20290759f0bcffabcf4e6901")

HEADER_LEN = 16          # MESHTASTIC_HEADER_LENGTH, src/mesh/RadioInterface.h
MAX_FRAME_LEN = 255      # MAX_LORA_PAYLOAD_LEN
BROADCAST = 0xFFFFFFFF   # NODENUM_BROADCAST, src/mesh/MeshTypes.h

# meshtastic/portnums.proto
PORT_TEXT_MESSAGE = 1
PORT_POSITION = 3
PORT_NODEINFO = 4
PORT_ROUTING = 5
PORT_TELEMETRY = 67
PORT_NAMES = {1: "TEXT_MESSAGE_APP", 3: "POSITION_APP", 4: "NODEINFO_APP",
              5: "ROUTING_APP", 67: "TELEMETRY_APP", 70: "TRACEROUTE_APP",
              71: "NEIGHBORINFO_APP", 73: "MAP_REPORT_APP"}

# modemPresetToParams(), src/mesh/MeshRadio.h: name -> (BW kHz, SF, CR 4/x).
# The name is what DisplayFormatters::getModemPresetDisplayName() returns;
# it doubles as the default channel's name.
PRESETS = {
    "LongFast":   (250.0, 11, 5),
    "LongSlow":   (125.0, 12, 8),
    "LongMod":    (125.0, 11, 8),
    "LongTurbo":  (500.0, 11, 8),
    "MediumSlow": (250.0, 10, 5),
    "MediumFast": (250.0, 9, 5),
    "ShortSlow":  (250.0, 8, 5),
    "ShortFast":  (250.0, 7, 5),
    "ShortTurbo": (500.0, 7, 5),
}

# RDEF() rows in src/mesh/RadioInterface.cpp: (freqStart, freqEnd) in MHz.
# Only regions whose profile has zero spacing and padding.
REGIONS = {
    "US":     (902.0, 928.0),
    "EU_433": (433.0, 434.0),
    "EU_868": (869.4, 869.65),
    "ANZ":    (915.0, 928.0),
}


def djb2(text):
    """hash() in src/mesh/RadioInterface.cpp, 32-bit wrapping."""
    h = 5381
    for c in text.encode():
        h = (h * 33 + c) & 0xFFFFFFFF
    return h


def frequency_slot(region, preset, channel_name=""):
    """(1-based slot, slot count, centre frequency in MHz).

    RadioInterface::frequencySlotCount(), resolveFrequencySlot() and the
    frequency line in applyModemConfig(). An empty channel name means the
    default channel, which is named after the preset.
    """
    start, end = REGIONS[region]
    bw_mhz = PRESETS[preset][0] / 1000.0
    slots = round((end - start) / bw_mhz)
    slot = djb2(channel_name or preset) % slots
    return slot + 1, slots, start + bw_mhz / 2 + slot * bw_mhz


def expand_psk(psk):
    """Channels::getKey(): the AES key for a channel's configured PSK.

    Returns b"" for "no encryption". Short keys are zero-padded to 16 or
    32 bytes as upstream does.
    """
    if len(psk) == 0:
        return b""
    if len(psk) == 1:
        if psk[0] == 0:
            return b""
        return DEFAULT_PSK[:-1] + bytes([(DEFAULT_PSK[-1] + psk[0] - 1) & 0xFF])
    if len(psk) < 16:
        return psk.ljust(16, b"\0")
    if len(psk) < 32 and len(psk) != 16:
        return psk.ljust(32, b"\0")
    return psk


def xor_hash(data):
    h = 0
    for b in data:
        h ^= b
    return h


def channel_hash(name, key):
    """Channels::hashFor() for a non-AEAD channel: the header's channel byte."""
    return xor_hash(name.encode()) ^ xor_hash(key)


def nonce(packet_id, from_node):
    """CryptoEngine::initNonce() with extraNonce 0, as channels use it.

    [packet id:4 LE][0:4][from:4 LE][block counter:4, starts at 0].
    """
    return struct.pack("<IIII", packet_id, 0, from_node, 0)


def aes_ctr(key, iv, data):
    """CryptoEngine::encryptAESCtr(). Encrypt and decrypt are the same."""
    c = Cipher(algorithms.AES(key), modes.CTR(iv)).encryptor()
    return c.update(data) + c.finalize()


def parse_header(frame):
    """PacketHeader, src/mesh/RadioInterface.h. Little-endian, 16 bytes."""
    if len(frame) < HEADER_LEN:
        raise ValueError("frame shorter than the 16-byte header")
    to, frm, pid, flags, chan, next_hop, relay = struct.unpack_from("<IIIBBBB", frame)
    return {
        "to": to, "from": frm, "id": pid,
        "hop_limit": flags & 0x07,
        "want_ack": bool(flags & 0x08),
        "via_mqtt": bool(flags & 0x10),
        "hop_start": (flags & 0xE0) >> 5,
        "channel": chan, "next_hop": next_hop, "relay_node": relay,
    }


def build_header(to, frm, pid, hop_limit=3, hop_start=3, want_ack=False,
                 via_mqtt=False, channel=0, next_hop=0, relay_node=0):
    flags = (hop_limit & 0x07) | (0x08 if want_ack else 0) \
        | (0x10 if via_mqtt else 0) | ((hop_start << 5) & 0xE0)
    return struct.pack("<IIIBBBB", to, frm, pid, flags, channel, next_hop, relay_node)


def _varint(buf, i):
    shift = value = 0
    while True:
        if i >= len(buf) or shift > 63:
            raise ValueError("bad varint")
        b = buf[i]
        i += 1
        value |= (b & 0x7F) << shift
        if not b & 0x80:
            return value, i
        shift += 7


def pb_fields(buf):
    """Decode one protobuf message into {field number: [values]}.

    Varints stay ints, fixed32/64 become ints, length-delimited fields
    stay bytes. Raises ValueError on anything malformed, which is how a
    wrong key shows up after decryption.
    """
    out = {}
    i = 0
    while i < len(buf):
        tag, i = _varint(buf, i)
        field, wire = tag >> 3, tag & 7
        if field == 0:
            raise ValueError("field number 0")
        if wire == 0:
            value, i = _varint(buf, i)
        elif wire == 1:
            if i + 8 > len(buf):
                raise ValueError("truncated fixed64")
            value = struct.unpack_from("<Q", buf, i)[0]
            i += 8
        elif wire == 2:
            n, i = _varint(buf, i)
            if i + n > len(buf):
                raise ValueError("truncated bytes")
            value = bytes(buf[i:i + n])
            i += n
        elif wire == 5:
            if i + 4 > len(buf):
                raise ValueError("truncated fixed32")
            value = struct.unpack_from("<I", buf, i)[0]
            i += 4
        else:
            raise ValueError("unsupported wire type %d" % wire)
        out.setdefault(field, []).append(value)
    return out


def parse_data(plain):
    """meshtastic.Data (mesh.proto): portnum = 1, payload = 2, bitfield = 9."""
    f = pb_fields(plain)
    port = f.get(1, [0])[0]
    payload = f.get(2, [b""])[0]
    if not isinstance(port, int) or not isinstance(payload, bytes) or port == 0:
        raise ValueError("not a Data message")
    return {"portnum": port, "payload": payload,
            "want_response": bool(f.get(3, [0])[0]),
            "bitfield": f.get(9, [None])[0]}


def build_text_data(text):
    """A Data message for TEXT_MESSAGE_APP, fields in tag order."""
    payload = text.encode()
    if len(payload) > 127:
        raise ValueError("test helper handles single-byte lengths only")
    return bytes([0x08, PORT_TEXT_MESSAGE, 0x12, len(payload)]) + payload


def describe(data):
    """One-line summary of a decoded Data message's payload."""
    port, payload = data["portnum"], data["payload"]
    try:
        if port == PORT_TEXT_MESSAGE:
            return "text %r" % payload.decode("utf-8", "replace")
        if port == PORT_NODEINFO:
            f = pb_fields(payload)  # meshtastic.User: id=1 long_name=2 short_name=3
            return "user id=%s long=%r short=%r" % tuple(
                f.get(n, [b""])[0].decode("utf-8", "replace") for n in (1, 2, 3))
        if port == PORT_POSITION:
            f = pb_fields(payload)  # meshtastic.Position: latitude_i=1 longitude_i=2 (sfixed32)
            lat, lon = (struct.unpack("<i", struct.pack("<I", f[n][0]))[0] / 1e7
                        if n in f else None for n in (1, 2))
            return "position lat=%s lon=%s" % (lat, lon)
    except (ValueError, struct.error, AttributeError):
        return "malformed payload (%d bytes)" % len(payload)
    return "%d payload bytes" % len(payload)


def decode_frame(frame, channels=None):
    """Decode one on-air frame. `channels` maps name -> configured PSK bytes.

    Defaults to the stock LongFast channel. Returns the header dict with
    `data` (parse_data result) and `channel_name` added when a channel with
    a matching hash decrypts the payload into a Data message, otherwise
    with `data` = None.
    """
    if channels is None:
        channels = {"LongFast": b"\x01"}
    hdr = parse_header(frame)
    hdr["data"] = None
    body = bytes(frame[HEADER_LEN:])
    for name, psk in channels.items():
        key = expand_psk(psk)
        if channel_hash(name, key) != hdr["channel"]:
            continue
        plain = aes_ctr(key, nonce(hdr["id"], hdr["from"]), body) if key else body
        try:
            hdr["data"] = parse_data(plain)
            hdr["channel_name"] = name
            break
        except ValueError:
            continue
    return hdr


def psk_from_base64(text):
    return base64.b64decode(text)
