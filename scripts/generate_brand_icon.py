#!/usr/bin/env python3
"""Create assets/icon/app_icon.png (1024×1024) for flutter_launcher_icons — no extra deps."""
from __future__ import annotations

import binascii
import os
import struct
import zlib


def _chunk(tag: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", binascii.crc32(tag + data) & 0xFFFFFFFF)


def main() -> None:
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = os.path.join(root, "assets", "icon", "app_icon.png")
    os.makedirs(os.path.dirname(out), exist_ok=True)

    w = h = 1024
    raw = bytearray()
    for y in range(h):
        raw.append(0)  # filter None
        for x in range(w):
            t = (x + y) / (w + h)
            r = int(0xF6 + (0x4F - 0xF6) * t * 0.45)
            g = int(0xF8 + (0x8C - 0xF8) * t * 0.45)
            b = int(0xFC + (0xFF - 0xFC) * t * 0.3)
            # "sticky note" corner shadow
            if x + y > 1450:
                r = max(0, r - 22)
                g = max(0, g - 18)
                b = max(0, b - 8)
            # center soft square (memo pad)
            if 220 < x < 804 and 240 < y < 784:
                r = min(255, r + 6)
                g = min(255, g + 6)
                b = min(255, b + 10)
            raw.extend((r, g, b, 255))

    comp = zlib.compress(bytes(raw), 9)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + _chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
        + _chunk(b"IDAT", comp)
        + _chunk(b"IEND", b"")
    )
    with open(out, "wb") as f:
        f.write(png)
    print(f"Wrote {out}")


if __name__ == "__main__":
    main()
