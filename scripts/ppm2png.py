#!/usr/bin/env python3
"""Minimal P6 PPM to PNG converter (no third-party imaging libraries)."""
import struct
import sys
import zlib
from pathlib import Path


def read_ppm(data: bytes):
    fields, index = [], 0
    while len(fields) < 4:
        while index < len(data) and data[index:index + 1].isspace():
            index += 1
        if data[index:index + 1] == b"#":
            while index < len(data) and data[index] != 0x0A:
                index += 1
            continue
        start = index
        while index < len(data) and not data[index:index + 1].isspace():
            index += 1
        fields.append(data[start:index])
    index += 1
    if fields[0] != b"P6":
        raise ValueError("not a binary PPM")
    return int(fields[1]), int(fields[2]), data[index:]


def write_png(path: Path, width: int, height: int, rgb: bytes):
    stride = width * 3
    raw = bytearray()
    for row in range(height):
        raw.append(0)
        raw += rgb[row * stride:(row + 1) * stride]

    def chunk(tag: bytes, payload: bytes) -> bytes:
        return (struct.pack(">I", len(payload)) + tag + payload +
                struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF))

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) +
           chunk(b"IDAT", zlib.compress(bytes(raw), 6)) + chunk(b"IEND", b""))
    path.write_bytes(png)


def main():
    if len(sys.argv) < 3:
        print("usage: ppm2png.py in.ppm out.png")
        return 2
    width, height, pixels = read_ppm(Path(sys.argv[1]).read_bytes())
    write_png(Path(sys.argv[2]), width, height, pixels)
    print(f"{sys.argv[2]}: {width}x{height}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
