#!/usr/bin/env python3
"""Generate Skylark's 1024x1024 app icon with the Python standard library only.

The binary PNG cannot be pushed through the text-only GitHub connector, so CI
runs this script before xcodebuild to (re)create
Skylark/Assets.xcassets/AppIcon.appiconset/icon-1024.png.

Design: diagonal blue gradient with a bold white "S" stroke (sampled cubic
Bezier, distance-field anti-aliased), drawn pixel by pixel.
"""

import math
import struct
import sys
import zlib
from pathlib import Path

SIZE = 1024

# Gradient endpoints (RGB): bright sky blue -> deep blue.
TOP = (46, 124, 246)
BOTTOM = (16, 52, 138)
WHITE = (255, 255, 255)


def cubic(p0, p1, p2, p3, steps):
    pts = []
    for i in range(steps + 1):
        t = i / steps
        u = 1.0 - t
        x = u**3 * p0[0] + 3 * u * u * t * p1[0] + 3 * u * t * t * p2[0] + t**3 * p3[0]
        y = u**3 * p0[1] + 3 * u * u * t * p1[1] + 3 * u * t * t * p2[1] + t**3 * p3[1]
        pts.append((x, y))
    return pts


def s_path():
    """Centerline of a bold S, as three cubic Bezier segments."""
    pts = []
    pts += cubic((668, 316), (612, 186), (402, 178), (378, 338), 90)
    pts += cubic((378, 338), (356, 486), (668, 524), (646, 682), 90)
    pts += cubic((646, 682), (626, 842), (396, 862), (348, 716), 90)
    return pts


PATH = s_path()
STROKE_HALF = 86.0  # half stroke width in px
# Bounding box of the stroke, for a cheap early-out per pixel.
MIN_X = min(p[0] for p in PATH) - STROKE_HALF - 2
MAX_X = max(p[0] for p in PATH) + STROKE_HALF + 2
MIN_Y = min(p[1] for p in PATH) - STROKE_HALF - 2
MAX_Y = max(p[1] for p in PATH) + STROKE_HALF + 2


def coverage(x, y):
    """Anti-aliased coverage (0..1) of the S stroke at pixel (x, y)."""
    if x < MIN_X or x > MAX_X or y < MIN_Y or y > MAX_Y:
        return 0.0
    best = None
    for px, py in PATH:
        dx = x - px
        if dx > STROKE_HALF + 2 or dx < -STROKE_HALF - 2:
            continue
        dy = y - py
        d2 = dx * dx + dy * dy
        if best is None or d2 < best:
            best = d2
    if best is None:
        return 0.0
    dist = math.sqrt(best)
    # 2px smooth edge.
    t = (STROKE_HALF + 1.0 - dist) / 2.0
    if t <= 0.0:
        return 0.0
    if t >= 1.0:
        return 1.0
    return t * t * (3.0 - 2.0 * t)


def render_rows():
    for y in range(SIZE):
        row = bytearray()
        row.append(0)  # PNG filter type: None
        for x in range(SIZE):
            # Diagonal gradient plus a soft radial highlight near top-left.
            t = (x * 0.35 + y * 0.65) / SIZE
            r = TOP[0] + (BOTTOM[0] - TOP[0]) * t
            g = TOP[1] + (BOTTOM[1] - TOP[1]) * t
            b = TOP[2] + (BOTTOM[2] - TOP[2]) * t
            hx = (x - 300) / 760.0
            hy = (y - 220) / 760.0
            glow = max(0.0, 1.0 - (hx * hx + hy * hy)) * 26.0
            r += glow
            g += glow
            b += glow
            c = coverage(x, y)
            if c > 0.0:
                r = r + (WHITE[0] - r) * c
                g = g + (WHITE[1] - g) * c
                b = b + (WHITE[2] - b) * c
            row.append(max(0, min(255, round(r))))
            row.append(max(0, min(255, round(g))))
            row.append(max(0, min(255, round(b))))
        yield bytes(row)


def chunk(tag, data):
    return (
        struct.pack(">I", len(data))
        + tag
        + data
        + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    )


def write_png(path):
    raw = b"".join(render_rows())
    ihdr = struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0)  # 8-bit RGB
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw, 9))
        + chunk(b"IEND", b"")
    )
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(png)
    return len(png)


def main(argv):
    if len(argv) > 1:
        out = Path(argv[1])
    else:
        out = (
            Path(__file__).resolve().parent.parent
            / "Skylark"
            / "Assets.xcassets"
            / "AppIcon.appiconset"
            / "icon-1024.png"
        )
    size = write_png(out)
    print(f"Wrote {out} ({SIZE}x{SIZE}, {size} bytes)")


if __name__ == "__main__":
    main(sys.argv)
