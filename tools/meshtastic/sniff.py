#!/usr/bin/env python3
"""Listen for Meshtastic traffic through a T-Deck and decode it on the host.

Switches the radio to the Meshtastic profile on the given frequency,
collects the frames the firmware posts on `radio/raw_rx`, decodes them
with mt_wire.py, and puts the radio back (MeshCore profile, saved
frequency and modulation) on exit. Nothing is written to prefs and
nothing is transmitted: the Meshtastic profile is receive-only.

    python3 tools/meshtastic/sniff.py /dev/ttyACM0 --freq 869.525 --seconds 600

--freq defaults to the EU_868 LongFast slot. --preset picks another modem
preset (its default channel is tried with the stock key). Other channels:
--channel NAME=BASE64PSK (repeatable). --raw prints undecoded hex as well.
"""

import argparse
import pathlib
import sys
import time

here = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(here))
sys.path.insert(0, str(here.parent / "remote"))
import mt_wire as mt  # noqa: E402
from ez_remote import EzRemote  # noqa: E402

START = """
local freq = %f
if _G.__mt_sub then ez.bus.unsubscribe(_G.__mt_sub) end
_G.__mt_rx = {}
_G.__mt_sub = ez.bus.subscribe("radio/raw_rx", function(_, m)
    if #_G.__mt_rx >= 64 then return end
    local hex = m.data:gsub(".", function(c) return string.format("%%02x", c:byte()) end)
    _G.__mt_rx[#_G.__mt_rx + 1] = string.format("%%s %%.0f %%.1f", hex, m.rssi, m.snr)
end)
ez.radio.set_frequency(freq)
local r = ez.radio.set_profile("meshtastic")
-- The profile is LongFast; other presets differ in BW / SF / CR only.
ez.radio.set_bandwidth(%f)
ez.radio.set_spreading_factor(%d)
ez.radio.set_coding_rate(%d)
return r
"""

DRAIN = """
local out = table.concat(_G.__mt_rx or {}, "\\n")
_G.__mt_rx = {}
return out
"""

STOP = """
if _G.__mt_sub then ez.bus.unsubscribe(_G.__mt_sub) end
_G.__mt_sub, _G.__mt_rx = nil, nil
local r = ez.radio.set_profile("meshcore")
require("services.radio_params").apply()
return r .. " " .. ez.radio.get_profile()
"""


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("port")
    ap.add_argument("--freq", type=float, default=869.525, help="centre frequency in MHz")
    ap.add_argument("--seconds", type=int, default=300)
    ap.add_argument("--preset", default="LongFast", choices=sorted(mt.PRESETS))
    ap.add_argument("--channel", action="append", default=[], metavar="NAME=BASE64PSK")
    ap.add_argument("--raw", action="store_true", help="print each frame as hex")
    args = ap.parse_args()

    channels = {args.preset: b"\x01"}
    for spec in args.channel:
        name, _, psk = spec.partition("=")
        channels[name] = mt.psk_from_base64(psk)

    dev = EzRemote(args.port)
    seen = decoded = 0
    try:
        print("profile:", dev.lua_exec(START % ((args.freq,) + mt.PRESETS[args.preset])))
        deadline = time.time() + args.seconds
        while time.time() < deadline:
            time.sleep(2)
            for line in (dev.lua_exec(DRAIN) or "").splitlines():
                hexframe, rssi, snr = line.split()
                frame = bytes.fromhex(hexframe)
                seen += 1
                if args.raw:
                    print("   ", hexframe)
                try:
                    pkt = mt.decode_frame(frame, channels)
                except ValueError as e:
                    print("%4d bytes rssi %s snr %s: %s" % (len(frame), rssi, snr, e))
                    continue
                head = "%4d bytes rssi %s snr %s  !%08x -> %s id %08x hops %d/%d ch 0x%02x" % (
                    len(frame), rssi, snr, pkt["from"],
                    "all" if pkt["to"] == mt.BROADCAST else "!%08x" % pkt["to"],
                    pkt["id"], pkt["hop_limit"], pkt["hop_start"], pkt["channel"])
                if pkt["data"]:
                    decoded += 1
                    port = pkt["data"]["portnum"]
                    print(head, mt.PORT_NAMES.get(port, "port %d" % port), mt.describe(pkt["data"]))
                else:
                    print(head, "(not decryptable with the given channels)")
    except KeyboardInterrupt:
        pass
    finally:
        print("restored:", dev.lua_exec(STOP))
        dev.close()
    print("%d frames, %d decoded" % (seen, decoded))


if __name__ == "__main__":
    main()
