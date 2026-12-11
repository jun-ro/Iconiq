#!/usr/bin/env python3
"""Generate the Iconiq app icon: a soft glowing orange circle on near-black.

Original artwork, drawn pixel by pixel with only the Python standard library.
Writes a 1024x1024 PNG to App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png
(or to the path given as the first argument).

    python3 scripts/make_icon.py
"""
import math
import struct
import sys
import zlib
from pathlib import Path

SIZE = 1024
CENTER = SIZE / 2.0
RADIUS = 300.0  # solid core radius, px
GLOW = 150.0    # falloff width of the halo outside the core, px

BACKGROUND = (6, 6, 7)          # #060607, the near-black in docs/design/mockup.html
CORE_EDGE = (243, 138, 52)      # #f38a34, also the halo colour so the core edge stays invisible
CORE_CENTER = (255, 180, 105)   # #ffb469, lighter toward the middle
GLOW_COLOR = CORE_EDGE


def blend(a, b, t):
    return a + (b - a) * t


def pixel(x, y):
    dx = x + 0.5 - CENTER
    dy = y + 0.5 - CENTER
    dist = math.sqrt(dx * dx + dy * dy)

    if dist <= RADIUS:
        # Gentle radial gradient inside the core.
        t = dist / RADIUS
        return tuple(round(blend(c, e, t)) for c, e in zip(CORE_CENTER, CORE_EDGE))

    # Soft halo fading into the background.
    falloff = math.exp(-((dist - RADIUS) / GLOW) ** 2)
    if falloff < 0.004:
        return BACKGROUND
    return tuple(round(blend(bg, glow, falloff)) for bg, glow in zip(BACKGROUND, GLOW_COLOR))


def chunk(kind, data):
    return (
        struct.pack(">I", len(data))
        + kind
        + data
        + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    )


def write_png(path):
    raw = bytearray()
    for y in range(SIZE):
        raw.append(0)  # filter type: none
        for x in range(SIZE):
            raw.extend(pixel(x, y))
    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0))  # 8-bit truecolor RGB
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9))
    png += chunk(b"IEND", b"")
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    Path(path).write_bytes(png)
    print(f"wrote {path} ({len(png)} bytes)")


if __name__ == "__main__":
    default = Path(__file__).resolve().parent.parent / "App" / "Assets.xcassets" / "AppIcon.appiconset" / "AppIcon-1024.png"
    write_png(sys.argv[1] if len(sys.argv) > 1 else default)
