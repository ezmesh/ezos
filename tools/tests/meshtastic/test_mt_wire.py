"""Known-answer tests for tools/meshtastic/mt_wire.py.

Expected values come from the upstream source (meshtastic/firmware at
eaaaa1b), from numbers Meshtastic publishes, or from a standard:

- default frequencies: the LongFast defaults Meshtastic documents per
  region (US slot 20 = 906.875 MHz, EU_868 slot 1 = 869.525 MHz,
  EU_433 slot 4 = 433.875 MHz, ANZ slot 20 = 919.875 MHz); the slot
  arithmetic is RadioInterface::applyModemConfig().
- default key: src/mesh/Channels.h `defaultpsk`; its base64 form
  "1PG7OiApB1nwvP+rz05pAQ==" is the documented default channel key.
- channel hash 0x08 for LongFast with the default key: the value every
  stock node puts in the header (xorHash in src/mesh/Channels.cpp).
- AES-CTR: NIST SP 800-38A F.5.1 (CTR-AES128.Encrypt), block 1.

Run: python3 tools/tests/meshtastic/test_mt_wire.py
"""

import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[2] / "meshtastic"))
import mt_wire as mt  # noqa: E402

failures = 0


def check(name, got, want):
    global failures
    if got != want:
        failures += 1
        print("FAIL %s: got %r, want %r" % (name, got, want))


def near(name, got, want):
    global failures
    if abs(got - want) > 1e-6:
        failures += 1
        print("FAIL %s: got %r, want %r" % (name, got, want))


# djb2: hash("") is the seed; one step by hand: 5381 * 33 + ord("a").
check("djb2 empty", mt.djb2(""), 5381)
check("djb2 a", mt.djb2("a"), 5381 * 33 + 97)
check("djb2 LongFast", mt.djb2("LongFast"), 0x07C63403)

# Frequency slots.
slot, count, mhz = mt.frequency_slot("US", "LongFast")
check("US slot", (slot, count), (20, 104))
near("US freq", mhz, 906.875)
slot, count, mhz = mt.frequency_slot("EU_868", "LongFast")
check("EU_868 slot", (slot, count), (1, 1))
near("EU_868 freq", mhz, 869.525)
slot, count, mhz = mt.frequency_slot("EU_433", "LongFast")
check("EU_433 slot", (slot, count), (4, 4))
near("EU_433 freq", mhz, 433.875)
slot, count, mhz = mt.frequency_slot("ANZ", "LongFast")
check("ANZ slot", (slot, count), (20, 52))
near("ANZ freq", mhz, 919.875)
# A named primary channel hashes its own name instead of the preset's.
slot, count, mhz = mt.frequency_slot("US", "LongFast", "a")
check("US named slot", slot, (5381 * 33 + 97) % 104 + 1)
# EU_868 is one LongFast slot wide, so the name cannot move it.
near("EU_868 named freq", mt.frequency_slot("EU_868", "LongFast", "private")[2], 869.525)

# LongFast modem parameters (the ezOS Meshtastic profile uses these).
check("LongFast params", mt.PRESETS["LongFast"], (250.0, 11, 5))

# PSK expansion.
check("default key base64", mt.psk_from_base64("1PG7OiApB1nwvP+rz05pAQ=="), mt.DEFAULT_PSK)
check("AQ== is 1 byte", mt.psk_from_base64("AQ=="), b"\x01")
check("psk index 1", mt.expand_psk(b"\x01"), mt.DEFAULT_PSK)
check("psk index 2", mt.expand_psk(b"\x02"), mt.DEFAULT_PSK[:-1] + b"\x02")
check("psk index 10", mt.expand_psk(b"\x0a"), mt.DEFAULT_PSK[:-1] + b"\x0a")
check("psk index 0", mt.expand_psk(b"\x00"), b"")
check("psk empty", mt.expand_psk(b""), b"")
check("psk short pads to 16", mt.expand_psk(b"abc"), b"abc" + b"\0" * 13)
check("psk 16 kept", mt.expand_psk(bytes(range(16))), bytes(range(16)))
check("psk 32 kept", mt.expand_psk(bytes(range(32))), bytes(range(32)))

# Channel hash.
check("xor LongFast", mt.xor_hash(b"LongFast"), 0x0A)
check("xor default key", mt.xor_hash(mt.DEFAULT_PSK), 0x02)
check("hash LongFast", mt.channel_hash("LongFast", mt.DEFAULT_PSK), 0x08)
check("hash unencrypted", mt.channel_hash("LongFast", b""), 0x0A)

# Nonce: packet id, four zero bytes, sender, zero block counter.
check("nonce", mt.nonce(0x11223344, 0xAABBCCDD).hex(),
      "44332211" "00000000" "ddccbbaa" "00000000")

# AES-CTR primitive, NIST SP 800-38A F.5.1 block 1.
check("aes-ctr nist",
      mt.aes_ctr(bytes.fromhex("2b7e151628aed2a6abf7158809cf4f3c"),
                 bytes.fromhex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"),
                 bytes.fromhex("6bc1bee22e409f96e93d7e117393172a")).hex(),
      "874d6191b620e3261bef6864990db6ce")

# Header: 16 bytes, little-endian, flags = hop_limit | want_ack | via_mqtt | hop_start << 5.
raw = bytes.fromhex("ffffffff" "78563412" "efcdab89" "6b" "08" "00" "12")
hdr = mt.parse_header(raw)
check("hdr to", hdr["to"], mt.BROADCAST)
check("hdr from", hdr["from"], 0x12345678)
check("hdr id", hdr["id"], 0x89ABCDEF)
check("hdr hop_limit", hdr["hop_limit"], 3)
check("hdr want_ack", hdr["want_ack"], True)
check("hdr via_mqtt", hdr["via_mqtt"], False)
check("hdr hop_start", hdr["hop_start"], 3)
check("hdr channel", hdr["channel"], 0x08)
check("hdr next_hop", hdr["next_hop"], 0)
check("hdr relay_node", hdr["relay_node"], 0x12)
check("hdr build", mt.build_header(mt.BROADCAST, 0x12345678, 0x89ABCDEF, hop_limit=3,
                                   hop_start=3, want_ack=True, channel=8, relay_node=0x12), raw)
check("hdr via_mqtt flag", mt.parse_header(raw[:12] + b"\x10" + raw[13:])["via_mqtt"], True)
try:
    mt.parse_header(raw[:15])
    check("short header rejected", False, True)
except ValueError:
    pass

# Data protobuf for a text message: tag 0x08 (field 1 varint) = 1,
# tag 0x12 (field 2 bytes) = "hi".
plain = bytes.fromhex("0801" "1202" "6869")
check("text data bytes", mt.build_text_data("hi"), plain)
data = mt.parse_data(plain)
check("data portnum", data["portnum"], mt.PORT_TEXT_MESSAGE)
check("data payload", data["payload"], b"hi")
check("data describe", mt.describe(data), "text 'hi'")
# With the bitfield a current node appends (field 9 varint, tag 0x48).
check("data bitfield", mt.parse_data(plain + bytes.fromhex("4801"))["bitfield"], 1)
for bad in (b"", b"\x12\x05hi", b"\x08", b"\x00\x01", b"\xff" * 12):
    try:
        mt.parse_data(bad)
        check("bad data %r rejected" % bad, False, True)
    except ValueError:
        pass

# Whole frame on the stock channel. The ciphertext was produced with
#   printf '\x08\x01\x12\x02hi' | openssl enc -aes-128-ctr \
#       -K d4f1bb3a20290759f0bcffabcf4e6901 -iv efcdab89000000007856341200000000
# an AES implementation independent of the one mt_wire uses.
frame = raw + bytes.fromhex("d416e529c602")
out = mt.decode_frame(frame)
check("frame channel", out.get("channel_name"), "LongFast")
check("frame text", out["data"] and out["data"]["payload"], b"hi")
# A different key with the same hash (two key bytes swapped): the hash
# matches, the plaintext is not a Data message.
swapped = mt.DEFAULT_PSK[1:2] + mt.DEFAULT_PSK[0:1] + mt.DEFAULT_PSK[2:]
check("swapped key same hash", mt.channel_hash("LongFast", swapped), 0x08)
check("frame wrong key", mt.decode_frame(frame, {"LongFast": swapped})["data"], None)
# Hash mismatch is skipped without trying the key.
check("frame other channel", mt.decode_frame(frame, {"Other": b"\x01"})["data"], None)
# Round trip through our own encryptor.
ct = mt.aes_ctr(mt.DEFAULT_PSK, mt.nonce(hdr["id"], hdr["from"]), plain)
check("frame encrypt matches", ct, frame[16:])

if failures:
    sys.exit(1)
print("mt_wire tests passed")
