#!/usr/bin/env python3
"""Convert a binary PPM (P6) produced by ZIPUI_DUMP into a PNG.

Usage: python3 tools/ppm_to_png.py frame.ppm frame.png

Pure standard library: no PIL, no external tools.
"""

import struct
import sys
import zlib


def read_ppm(path):
    data = open(path, "rb").read()
    fields = data.split(b"\n", 3)
    if fields[0] != b"P6":
        raise SystemExit("not a binary PPM (P6)")
    width, height = map(int, fields[1].split())
    maxval = int(fields[2])
    if maxval != 255:
        raise SystemExit("only 8-bit PPMs are supported")
    pixels = fields[3]
    if len(pixels) < width * height * 3:
        raise SystemExit("truncated PPM")
    return width, height, pixels


def chunk(tag, payload):
    return (
        struct.pack(">I", len(payload))
        + tag
        + payload
        + struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF)
    )


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    width, height, pixels = read_ppm(sys.argv[1])
    raw = b"".join(
        b"\x00" + pixels[y * width * 3 : (y + 1) * width * 3] for y in range(height)
    )
    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(raw, 9))
    png += chunk(b"IEND", b"")
    open(sys.argv[2], "wb").write(png)
    print(f"wrote {sys.argv[2]} ({width}x{height})")


if __name__ == "__main__":
    main()
