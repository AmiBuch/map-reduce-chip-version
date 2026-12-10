#!/usr/bin/env python3
"""bin2mem.py <in.bin> <out.mem> <bytes> -- SPEC 11 format: one 32-bit hex word per
line, little-endian words, word-address order from address 0, zero-padded to <bytes>."""
import sys

data = open(sys.argv[1], "rb").read()
size = int(sys.argv[3], 0)
if len(data) > size:
    sys.exit("bin2mem: %s is %d bytes, limit %d" % (sys.argv[1], len(data), size))
data = data + bytes(size - len(data))
with open(sys.argv[2], "w") as f:
    for i in range(0, size, 4):
        f.write("%08x\n" % int.from_bytes(data[i:i + 4], "little"))
