#!/usr/bin/env python3
"""Regenerates Resources/AppIcon.png (1024x1024) — a teal→blue rounded plate with a half-filled shield.

Pure Python (zlib + struct, no Pillow). build_app.sh turns this master into AppIcon.icns with the
stock macOS tools `sips` and `iconutil`, so this script is only needed when the artwork changes:

    python3 scripts/make_icon_master.py
"""
import struct, zlib, os, sys

S = 1024
SS = 2                      # supersampling per axis for smooth edges
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Resources", "AppIcon.png")

def inside_round_rect(x, y, x0, y0, x1, y1, r):
    if x < x0 or x > x1 or y < y0 or y > y1:
        return False
    cx = min(max(x, x0 + r), x1 - r)
    cy = min(max(y, y0 + r), y1 - r)
    return (x - cx) ** 2 + (y - cy) ** 2 <= r * r

# Shield outline in unit coordinates (x right, y down), convex, clockwise
SHIELD = [(0.50, 0.19), (0.75, 0.28), (0.75, 0.53), (0.50, 0.82), (0.25, 0.53), (0.25, 0.28)]

def inside_convex(x, y, poly):
    sign = 0
    n = len(poly)
    for i in range(n):
        x1, y1 = poly[i]
        x2, y2 = poly[(i + 1) % n]
        cross = (x2 - x1) * (y - y1) - (y2 - y1) * (x - x1)
        if cross == 0:
            continue
        s = 1 if cross > 0 else -1
        if sign == 0:
            sign = s
        elif s != sign:
            return False
    return True

TOP = (34, 173, 168)        # teal
BOTTOM = (20, 77, 163)      # blue

def shade(px, py):
    """Returns (r, g, b, a) for a point in pixel space, or None for transparent."""
    m = 0.06 * S
    if not inside_round_rect(px, py, m, m, S - m, S - m, 0.22 * S):
        return None
    t = (py - m) / (S - 2 * m)
    r = TOP[0] + (BOTTOM[0] - TOP[0]) * t
    g = TOP[1] + (BOTTOM[1] - TOP[1]) * t
    b = TOP[2] + (BOTTOM[2] - TOP[2]) * t
    ux, uy = px / S, py / S
    if inside_convex(ux, uy, SHIELD):
        # left half solid white, right half a translucent echo of it ("shield.lefthalf.filled")
        k = 1.0 if ux < 0.5 else 0.30
        r, g, b = r + (255 - r) * k, g + (255 - g) * k, b + (255 - b) * k
    return (r, g, b, 255.0)

def render():
    rows = []
    n = SS * SS
    for y in range(S):
        row = bytearray([0])                       # PNG filter type 0
        for x in range(S):
            sr = sg = sb = sa = 0.0
            for j in range(SS):
                for i in range(SS):
                    c = shade(x + (i + 0.5) / SS, y + (j + 0.5) / SS)
                    if c:
                        sr += c[0]; sg += c[1]; sb += c[2]; sa += c[3]
            if sa == 0:
                row += b"\x00\x00\x00\x00"
            else:
                cov = sa / 255.0
                row += bytes((int(sr / cov + 0.5), int(sg / cov + 0.5), int(sb / cov + 0.5), int(sa / n + 0.5)))
        rows.append(bytes(row))
    return b"".join(rows)

def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

def main():
    raw = render()
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", S, S, 8, 6, 0, 0, 0)) \
          + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "wb") as f:
        f.write(png)
    print("wrote", os.path.normpath(OUT), len(png), "bytes")

if __name__ == "__main__":
    sys.exit(main())
