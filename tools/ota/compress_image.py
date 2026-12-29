#!/usr/bin/env python3
"""Write the zlib-compressed OTA image that devices download.

Usage: compress_image.py <firmware-full.bin> <firmware-full.bin.zz>

The output is a standard zlib stream (RFC 1950, level 9, 32 KB window), so
`python -c "import zlib,sys; ..."` or `zlib-flate -uncompress` restores the
input. The on-device streamer (pullFullTask in
src/lua/bindings/ota_bindings.cpp) inflates it with the ROM tinfl and a
32 KB window, which is why the window must not exceed 32 KB.
"""

import sys
import zlib


def main(argv):
    if len(argv) != 3:
        sys.stderr.write("usage: compress_image.py <in> <out>\n")
        return 2
    with open(argv[1], "rb") as f:
        raw = f.read()
    packed = zlib.compress(raw, 9)
    if zlib.decompress(packed) != raw:
        sys.stderr.write("compress_image: round trip mismatch\n")
        return 1
    with open(argv[2], "wb") as f:
        f.write(packed)
    print(f"compress_image: {len(raw)} -> {len(packed)} bytes "
          f"({100 * len(packed) / len(raw):.0f}%)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
