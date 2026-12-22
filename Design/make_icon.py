#!/usr/bin/env python3
"""
make_icon.py: draws the app icon and writes Design/AppIcon.svg and the three PNGs in
Waytrace/Assets.xcassets/AppIcon.appiconset (normal, dark and tinted).

    python3 Design/make_icon.py        (needs rsvg-convert, from librsvg, and Pillow)

A road runs in from the corner, turns into a trail of points, and ends at a red pocket
compass. The road, its dashes and the points all follow one curve.
"""
import math
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "Waytrace", "Assets.xcassets", "AppIcon.appiconset")

# One curve, corner to compass, as two cubic Beziers that meet smoothly.
A = ((-140, 978), (195, 978), (185, 700), (412, 632))
B = ((412, 632), (560, 588), (668, 575), (708, 452))
ROAD_W, DASH_W = 204, 19
COMPASS = (722, 318, 1.27)          # x, y, scale
DOTS = (.215, .505, .795)           # how far along B, by distance
DOT_R = 29

THEMES = {
    "AppIcon": dict(bg=("#37434B", "#12171A"), road=("#FFC91F", "#EFA900"), edge="#C98A00", dash="#23292D",
                    dot="#FFFFFF", red=("#F4474A", "#CF2630"), face=("#FFFFFF", "#E9EDF0"), tick="#B9C1C7",
                    south="#2B3238", shade=".38", pin="#FFFFFF"),
    "AppIcon-Dark": dict(bg=("#1B2125", "#07090A"), road=("#F5BE1A", "#DB9A00"), edge="#A87300", dash="#14181A",
                         dot="#F2F4F5", red=("#EE4246", "#C2222C"), face=("#F7F9FA", "#DDE2E6"), tick="#AEB7BD",
                         south="#22282D", shade=".5", pin="#F7F9FA"),
    # iOS colours this one itself, from how light each part is.
    "AppIcon-Tinted": dict(bg=("#000000", "#000000"), road=("#DADADA", "#B4B4B4"), edge="#7A7A7A", dash="#000000",
                           dot="#FFFFFF", red=("#FFFFFF", "#E2E2E2"), face=("#101010", "#000000"), tick="#6A6A6A",
                           south="#7C7C7C", shade="0", pin="#000000", needle="#FFFFFF"),
}


def at(c, t):
    u = 1 - t
    return tuple(u**3 * c[0][k] + 3 * u * u * t * c[1][k] + 3 * u * t * t * c[2][k] + t**3 * c[3][k] for k in (0, 1))


def d(c):
    return "M {} {} C {} {} {} {} {} {}".format(*(f"{v:g}" for p in c for v in p))


def length(c, n=2000):
    pts = [at(c, i / n) for i in range(n + 1)]
    return sum(math.dist(p, q) for p, q in zip(pts, pts[1:]))


def along(c, f, n=2000):
    """The point a fraction f of the way along the curve."""
    pts = [at(c, i / n) for i in range(n + 1)]
    left = f * length(c, n)
    for p, q in zip(pts, pts[1:]):
        left -= math.dist(p, q)
        if left <= 0:
            return q
    return pts[-1]


def svg(t):
    # Dashes are laid out from the road's end back, so it always finishes on a half gap.
    on, off = 58, 46
    total = length(A)
    offset = (on + off / 2 - total) % (on + off)
    dots = "".join(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="{DOT_R}" fill="{t["dot"]}"/>'
                   for x, y in (along(B, f) for f in DOTS))
    cx, cy, s = COMPASS
    needle = t.get("needle", "url(#red)")
    ticks = "".join(f'<rect x="-5" y="-78" width="10" height="19" rx="5" fill="{t["tick"]}" transform="rotate({a})"/>'
                    for a in (0, 90, 180, 270))
    return f'''<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
<defs>
<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{t['bg'][0]}"/><stop offset="1" stop-color="{t['bg'][1]}"/></linearGradient>
<linearGradient id="road" gradientUnits="userSpaceOnUse" x1="420" y1="520" x2="60" y2="1024"><stop offset="0" stop-color="{t['road'][0]}"/><stop offset="1" stop-color="{t['road'][1]}"/></linearGradient>
<linearGradient id="red" gradientUnits="userSpaceOnUse" x1="0" y1="-150" x2="0" y2="120"><stop offset="0" stop-color="{t['red'][0]}"/><stop offset="1" stop-color="{t['red'][1]}"/></linearGradient>
<linearGradient id="face" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{t['face'][0]}"/><stop offset="1" stop-color="{t['face'][1]}"/></linearGradient>
<radialGradient id="shade"><stop offset=".72" stop-color="#000" stop-opacity="{t['shade']}"/><stop offset="1" stop-color="#000" stop-opacity="0"/></radialGradient>
</defs>
<rect width="1024" height="1024" fill="url(#bg)"/>
<path d="{d(A)}" fill="none" stroke="{t['edge']}" stroke-width="{ROAD_W}"/>
<path d="{d(A)}" fill="none" stroke="url(#road)" stroke-width="{ROAD_W - 20}"/>
<path d="{d(A)}" fill="none" stroke="{t['dash']}" stroke-width="{DASH_W}" stroke-dasharray="{on} {off}" stroke-dashoffset="{offset:.1f}"/>
<circle cx="{cx}" cy="{cy + 14}" r="{150 * s:.0f}" fill="url(#shade)"/>
{dots}
<g transform="translate({cx},{cy}) scale({s})">
<circle cy="-138" r="25" fill="none" stroke="url(#red)" stroke-width="17"/>
<rect x="-21" y="-130" width="42" height="24" rx="8" fill="url(#red)"/>
<circle r="120" fill="url(#red)"/>
<circle r="89" fill="url(#face)"/>
{ticks}
<g transform="rotate(35)"><path d="M 0 -72 L 24 0 L -24 0 Z" fill="{needle}" stroke="{needle}" stroke-width="10" stroke-linejoin="round"/><path d="M 0 72 L 24 0 L -24 0 Z" fill="{t['south']}" stroke="{t['south']}" stroke-width="10" stroke-linejoin="round"/></g>
<circle r="11" fill="{t['pin']}"/>
</g>
</svg>
'''


def main(out=OUT, svg_out=os.path.join(ROOT, "Design", "AppIcon.svg")):
    from PIL import Image
    for name, theme in THEMES.items():
        text = svg(theme)
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "icon.svg")
            with open(path, "w", encoding="utf-8") as fh:
                fh.write(text)
            png = os.path.join(tmp, "icon.png")
            subprocess.run(["rsvg-convert", "-w", "1024", "-h", "1024", "-o", png, path], check=True)
            # iOS wants no transparency in an app icon.
            Image.open(png).convert("RGB").save(os.path.join(out, f"{name}.png"))
        if name == "AppIcon":
            with open(svg_out, "w", encoding="utf-8") as fh:
                fh.write(text)


if __name__ == "__main__":
    main(*sys.argv[1:3])
