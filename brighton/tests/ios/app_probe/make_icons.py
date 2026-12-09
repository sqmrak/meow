#!/usr/bin/env python3
"""writes Icon.png (57) and Icon@2x.png (114) in the crushed png form ios apps ship (CgBI):
raw deflate data and premultiplied BGRA, which android cannot decode as it is"""
import struct
import sys
import zlib

def crc(data):
    return zlib.crc32(data) & 0xFFFFFFFF

def chunk(kind, payload):
    return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", crc(kind + payload))

def icon(size):
    rows = []
    for y in range(size):
        row = bytearray([0])
        for x in range(size):
            dx, dy = x - size / 2 + 0.5, y - size / 2 + 0.5
            inside = max(abs(dx), abs(dy)) < size / 2 - 1
            circle = dx * dx + dy * dy < (size * 0.28) ** 2
            if not inside:
                r, g, b, a = 0, 0, 0, 0
            elif circle:
                r, g, b, a = 255, 255, 255, 255
            else:
                r, g, b, a = 26 + y * 40 // size, 178, 77, 255
            # premultiplied, blue first
            row += bytes([b * a // 255, g * a // 255, r * a // 255, a])
        rows.append(bytes(row))
    compressor = zlib.compressobj(9, zlib.DEFLATED, -15)
    data = compressor.compress(b"".join(rows)) + compressor.flush()
    header = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"CgBI", bytes([0x50, 0x00, 0x20, 0x06])) + chunk(b"IHDR", header) + chunk(b"IDAT", data) + chunk(b"IEND", b"")

if __name__ == "__main__":
    out = sys.argv[1]
    open(out + "/Icon.png", "wb").write(icon(57))
    open(out + "/Icon@2x.png", "wb").write(icon(114))
