"""Print the number of distinct colours in a 24-bit BMP (stdlib only).

Used by demo.sh to tell a drawn map from an empty Map screen.
"""
import struct
import sys

with open(sys.argv[1], "rb") as f:
    data = f.read()
offset = struct.unpack_from("<I", data, 10)[0]
width, height = struct.unpack_from("<ii", data, 18)
bpp = struct.unpack_from("<H", data, 28)[0]
if bpp != 24:
    sys.exit("expected a 24-bit BMP, got %d bpp" % bpp)
stride = (width * 3 + 3) & ~3
colours = set()
for row in range(abs(height)):
    base = offset + row * stride
    line = data[base:base + width * 3]
    colours.update(line[i:i + 3] for i in range(0, len(line), 3))
print(len(colours))
