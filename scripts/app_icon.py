#!/usr/bin/env python3
"""Draws the Halyard app icon and writes it into the client's platform folders.

A sail on its mast, hoisted by an amber halyard over a sheave at the
masthead, in the app's accent blue on its dark background.

    python3 scripts/app_icon.py          # needs Pillow
"""
import json
import math
import os
import sys

from PIL import Image, ImageDraw, ImageFilter

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'client')
S = 4  # supersampling
N = 1024 * S

BG_TOP, BG_BOTTOM = (31, 36, 46), (11, 12, 15)
SAIL_TOP, SAIL_BOTTOM = (178, 196, 255), (110, 136, 245)
JIB_TOP, JIB_BOTTOM = (120, 140, 214), (70, 88, 160)
MAST = (226, 230, 237)
HALYARD = (245, 181, 68)


def gradient(size, top, bottom):
    w, h = size
    g = Image.new('RGB', (1, h))
    for y in range(h):
        t = y / (h - 1)
        g.putpixel((0, y), tuple(round(a + (b - a) * t) for a, b in zip(top, bottom)))
    return g.resize((w, h))


def curve(p0, c, p1, steps=64):
    """Points along a quadratic Bézier."""
    out = []
    for i in range(steps + 1):
        t = i / steps
        out.append(tuple((1 - t) ** 2 * a + 2 * (1 - t) * t * b + t * t * d for a, b, d in zip(p0, c, p1)))
    return out


def art():
    """The full-bleed square artwork, at N×N."""
    k = S
    img = gradient((N, N), BG_TOP, BG_BOTTOM).convert('RGBA')

    # A soft glow behind the sail.
    glow = Image.new('RGBA', (N, N), (0, 0, 0, 0))
    ImageDraw.Draw(glow).ellipse([300 * k, 260 * k, 860 * k, 820 * k], fill=(138, 164, 255, 70))
    img.alpha_composite(glow.filter(ImageFilter.GaussianBlur(120 * k)))

    def fill(points, top, bottom):
        mask = Image.new('L', (N, N), 0)
        ImageDraw.Draw(mask).polygon([(x * k, y * k) for x, y in points], fill=255)
        img.paste(gradient((N, N), top, bottom), (0, 0), mask)

    mast_x, head_y, foot_y = 452, 196, 792
    # Mainsail: luff on the mast, the leech bellied out by the wind.
    fill([(mast_x + 22, 248)] + curve((mast_x + 22, 248), (720, 470), (790, 760)) + [(mast_x + 22, 760)],
         SAIL_TOP, SAIL_BOTTOM)
    # Jib ahead of the mast.
    fill([(mast_x - 50, 320)] + curve((mast_x - 50, 320), (290, 570), (226, 760)) + [(mast_x - 50, 760)],
         JIB_TOP, JIB_BOTTOM)

    d = ImageDraw.Draw(img)
    # Mast.
    d.rounded_rectangle([(mast_x - 9) * k, head_y * k, (mast_x + 9) * k, foot_y * k], radius=9 * k, fill=MAST)
    # Hull.
    hull = [(206, 806)] + curve((206, 806), (512, 830), (826, 806)) + curve((826, 806), (760, 884), (650, 892)) \
        + [(374, 892)] + list(reversed(curve((206, 806), (258, 884), (374, 892))))
    d.polygon([(x * k, y * k) for x, y in hull], fill=MAST)

    # Halyard: from the head of the sail up over the sheave and down the
    # mast to a cleat.
    w = 15 * k
    sheave_y, r = head_y + 4, 28
    d.line([((mast_x + 22) * k, 248 * k), ((mast_x + r) * k, sheave_y * k)], fill=HALYARD, width=w)
    d.arc([(mast_x - r) * k, (sheave_y - r) * k, (mast_x + r) * k, (sheave_y + r) * k], 180, 360, fill=HALYARD,
          width=w)
    d.line([((mast_x - r) * k, sheave_y * k), ((mast_x - r) * k, 700 * k)], fill=HALYARD, width=w)
    d.rounded_rectangle([(mast_x - r - 22) * k, 692 * k, (mast_x - r + 22) * k, 714 * k], radius=11 * k, fill=HALYARD)
    d.ellipse([(mast_x - 9) * k, (sheave_y - 9) * k, (mast_x + 9) * k, (sheave_y + 9) * k], fill=HALYARD)
    return img


def squircle(size, radius):
    mask = Image.new('L', (size, size), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, size - 1, size - 1], radius=radius, fill=255)
    return mask


def rounded(full):
    """The macOS style: a rounded square on Apple's 1024 grid (824 body) with a shadow."""
    body, radius = 824 * S, 185 * S
    off = (N - body) // 2
    out = Image.new('RGBA', (N, N), (0, 0, 0, 0))
    shadow = Image.new('RGBA', (N, N), (0, 0, 0, 0))
    shadow.paste((0, 0, 0, 110), (off, off + 12 * S), squircle(body, radius))
    out.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(14 * S)))
    tile = full.resize((body, body), Image.LANCZOS)
    out.paste(tile, (off, off), squircle(body, radius))
    return out


def save(img, path, px):
    img.resize((px, px), Image.LANCZOS).save(path)
    print(path)


def main():
    full = art()
    mac = rounded(full)
    flat = full.convert('RGB')  # iOS masks the corners itself and rejects alpha

    d = os.path.join(ROOT, 'macos/Runner/Assets.xcassets/AppIcon.appiconset')
    for px in (16, 32, 64, 128, 256, 512, 1024):
        save(mac, os.path.join(d, f'app_icon_{px}.png'), px)

    d = os.path.join(ROOT, 'ios/Runner/Assets.xcassets/AppIcon.appiconset')
    for im in json.load(open(os.path.join(d, 'Contents.json')))['images']:
        if 'filename' in im:
            pt = float(im['size'].split('x')[0])
            save(flat, os.path.join(d, im['filename']), round(pt * int(im['scale'][0])))

    ico = os.path.join(ROOT, 'windows/runner/resources/app_icon.ico')
    mac.resize((256, 256), Image.LANCZOS).save(ico, sizes=[(s, s) for s in (16, 24, 32, 48, 64, 128, 256)])
    print(ico)

    # Shown on the pairing screen.
    save(mac, os.path.join(ROOT, 'assets/icon.png'), 512)


if __name__ == '__main__':
    sys.exit(main())
