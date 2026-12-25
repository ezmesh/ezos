#!/usr/bin/env python3
"""Send line commands to an ezOS home node's UART without resetting it.

The Heltec V3's CP2102 drives EN and IO0 from DTR/RTS, so a plain
``serial.Serial(port)`` pulses the reset line and reboots the node. This
tool creates the port unopened, sets DTR and RTS low first, then opens it,
so the running node (and its uptime) is left alone.

    python tools/home/home_uart.py /dev/ttyUSB0 status
    python tools/home/home_uart.py /dev/ttyUSB0 status --wait 3

Lines mentioning wifi credentials (``ssid``/``pass``/``token``) are
redacted on output, since ``status`` prints the configured SSID.
"""

import argparse
import re
import sys
import time

import serial

REDACT = re.compile(r"(ssid|pass\w*|psk|token|secret)(\s*[=:]\s*|\s+)(\S+)", re.I)


def open_no_reset(port, baudrate=115200, timeout=0.2):
    """Open ``port`` with DTR/RTS held inactive so the node does not reboot."""
    ser = serial.Serial()
    ser.port = port
    ser.baudrate = baudrate
    ser.timeout = timeout
    # The usual two-transistor auto-reset pulls EN low while RTS is
    # asserted and DTR is not. Linux asserts both on open and pyserial
    # applies DTR before RTS, so "dtr=False, rts=False" passes through
    # exactly that state and resets the node. Release RTS first instead
    # (DTR still asserted only touches IO0, which is sampled at reset),
    # then release DTR.
    ser.dtr = True
    ser.rts = False
    ser.open()
    ser.dtr = False
    return ser


def redact(line):
    return REDACT.sub(lambda m: m.group(1) + m.group(2) + "<redacted>", line)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("port")
    ap.add_argument("command", nargs="*", help="line to send (omit to only listen)")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--wait", type=float, default=1.5, help="seconds to read after sending")
    args = ap.parse_args()
    ser = open_no_reset(args.port, args.baud)
    try:
        ser.reset_input_buffer()
        if args.command:
            ser.write((" ".join(args.command) + "\n").encode())
        end = time.time() + args.wait
        buf = b""
        while time.time() < end:
            buf += ser.read(512)
        for line in buf.decode("utf-8", "replace").splitlines():
            print(redact(line))
    finally:
        ser.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
