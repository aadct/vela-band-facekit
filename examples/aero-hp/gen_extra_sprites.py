#!/usr/bin/env python3
"""Generate blank pill templates and 4x-supersampled Aero jewel icons for configurable slots."""

from __future__ import annotations

import math
from pathlib import Path
from PIL import Image, ImageDraw, ImageOps

ASSETS = Path(__file__).resolve().parent / "assets"


def make_blank_pills(assets_dir: Path = ASSETS) -> None:
    """Create text-free pill templates from rendered pill edges."""
    sp = Image.open(assets_dir / "pill_spo2.png").convert("RGBA")
    w, h = sp.size  # 90 x 42
    cap_w = 22
    rcap = sp.crop((w - cap_w, 0, w, h))
    lcap = ImageOps.mirror(rcap)
    col = sp.crop((68, 0, 69, h))
    out_small = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    out_small.paste(lcap, (0, 0))
    for x in range(cap_w, w - cap_w):
        out_small.paste(col, (x, 0))
    out_small.paste(rcap, (w - cap_w, 0))
    out_small.save(assets_dir / "pill_small.png")

    st = Image.open(assets_dir / "pill_steps.png").convert("RGBA")
    w2, h2 = st.size  # 146 x 40
    cap_w2 = 22
    rcap2 = st.crop((w2 - cap_w2, 0, w2, h2))
    lcap2 = ImageOps.mirror(rcap2)
    col2 = st.crop((80, 0, 81, h2))
    out_wide = Image.new("RGBA", (w2, h2), (0, 0, 0, 0))
    out_wide.paste(lcap2, (0, 0))
    for x in range(cap_w2, w2 - cap_w2):
        out_wide.paste(col2, (x, 0))
    out_wide.paste(rcap2, (w2 - cap_w2, 0))
    out_wide.save(assets_dir / "pill_wide.png")


def draw_jewel(size: int, c_top, c_mid, c_bot, glyph_fn) -> Image.Image:
    S = 4
    W = size * S
    im = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    px = im.load()
    cx = cy = (W - 1) / 2.0
    r = W * 0.465

    for y in range(W):
        for x in range(W):
            dx, dy = (x - cx) / r, (y - cy) / r
            d2 = dx * dx + dy * dy
            if d2 > 1.0:
                continue
            d = math.sqrt(d2)
            alpha = 255
            if d > 0.94:
                alpha = int(255 * max(0.0, (1.0 - d) / 0.06))

            t = max(0.0, min(1.0, (dy + 1.0) * 0.5))
            if t < 0.5:
                u = t * 2.0
                rgb = [int(c_top[i] * (1 - u) + c_mid[i] * u) for i in range(3)]
            else:
                u = (t - 0.5) * 2.0
                rgb = [int(c_mid[i] * (1 - u) + c_bot[i] * u) for i in range(3)]

            glow_d = math.sqrt(dx * dx + (dy - 0.55) ** 2)
            if glow_d < 0.7:
                g = (1.0 - glow_d / 0.7) ** 1.6 * 0.45
                rgb = [min(255, int(c + (255 - c) * g)) for c in rgb]

            if d > 0.75:
                rim = ((d - 0.75) / 0.25) * 0.35
                rgb = [int(c * (1 - rim)) for c in rgb]

            gx, gy = dx / 0.64, (dy + 0.50) / 0.34
            if gx * gx + gy * gy < 1.0 and dy < -0.15:
                spec = max(0.0, (1.0 - math.sqrt(gx * gx + gy * gy)) * (-dy - 0.15) / 0.85)
                spec = min(0.88, spec * 1.35)
                rgb = [min(255, int(c + (255 - c) * spec)) for c in rgb]

            px[x, y] = (rgb[0], rgb[1], rgb[2], alpha)

    ov = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    dr = ImageDraw.Draw(ov)
    glyph_fn(dr, W)
    im = Image.alpha_composite(im, ov)
    return im.resize((size, size), Image.Resampling.LANCZOS)


def glyph_hr(dr, W):
    cx, cy = W * 0.50, W * 0.54
    pts = []
    for k in range(60):
        t = (k / 60.0) * 2 * math.pi
        hx = 16 * (math.sin(t) ** 3)
        hy = -(13 * math.cos(t) - 5 * math.cos(2 * t) - 2 * math.cos(3 * t) - math.cos(4 * t))
        pts.append((cx + hx * W * 0.0155, cy + hy * W * 0.0155))
    dr.polygon(pts, fill=(255, 255, 255, 245))


def glyph_spo2(dr, W):
    s = W / 96.0
    dr.ellipse([22 * s, 27 * s, 54 * s, 63 * s], outline=(255, 255, 255, 250), width=max(2, int(7 * s)))
    pts = [
        (58 * s, 52 * s), (65 * s, 46 * s), (72 * s, 50 * s),
        (71 * s, 57 * s), (58 * s, 67 * s), (74 * s, 67 * s),
    ]
    dr.line(pts, fill=(255, 255, 255, 250), width=max(2, int(5.2 * s)), joint="curve")


def glyph_steps(dr, W):
    s = W / 96.0
    dr.ellipse([24 * s, 22 * s, 42 * s, 50 * s], fill=(255, 255, 255, 248))
    dr.ellipse([27 * s, 54 * s, 41 * s, 67 * s], fill=(255, 255, 255, 248))
    dr.ellipse([51 * s, 32 * s, 69 * s, 60 * s], fill=(255, 255, 255, 232))
    dr.ellipse([51 * s, 64 * s, 65 * s, 77 * s], fill=(255, 255, 255, 232))


def glyph_cal(dr, W):
    s = W / 96.0
    outer = [
        (50 * s, 18 * s), (66 * s, 38 * s), (71 * s, 54 * s),
        (65 * s, 70 * s), (48 * s, 76 * s), (31 * s, 70 * s),
        (26 * s, 53 * s), (34 * s, 36 * s), (41 * s, 44 * s),
        (42 * s, 28 * s),
    ]
    dr.polygon(outer, fill=(255, 255, 255, 248))
    inner = [(49 * s, 47 * s), (58 * s, 59 * s), (53 * s, 70 * s), (44 * s, 70 * s), (40 * s, 60 * s)]
    dr.polygon(inner, fill=(255, 165, 40, 235))


def glyph_stress(dr, W):
    s = W / 96.0
    pts = [
        (17 * s, 50 * s), (32 * s, 50 * s), (41 * s, 28 * s),
        (51 * s, 69 * s), (61 * s, 40 * s), (68 * s, 50 * s), (79 * s, 50 * s),
    ]
    dr.line(pts, fill=(255, 255, 255, 250), width=max(2, int(6.5 * s)), joint="curve")


def generate_all(assets_dir: Path = ASSETS) -> None:
    assets_dir.mkdir(parents=True, exist_ok=True)
    make_blank_pills(assets_dir)
    draw_jewel(24, (190, 22, 58), (255, 59, 92), (255, 164, 178), glyph_hr).save(assets_dir / "ico_hr.png")
    draw_jewel(24, (8, 102, 184), (20, 184, 255), (168, 255, 255), glyph_spo2).save(assets_dir / "ico_spo2.png")
    draw_jewel(24, (22, 128, 16), (65, 204, 43), (200, 255, 122), glyph_steps).save(assets_dir / "ico_steps.png")
    draw_jewel(24, (190, 68, 5), (255, 145, 24), (255, 224, 118), glyph_cal).save(assets_dir / "ico_cal.png")
    draw_jewel(24, (92, 42, 178), (156, 96, 255), (222, 194, 255), glyph_stress).save(assets_dir / "ico_stress.png")


if __name__ == "__main__":
    generate_all()
    print("Generated blank pills and Aero icons cleanly.")
