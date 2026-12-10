"""Draws the Hub app icon (three-node glyph, electric blue top node) as 1024 px RGB PNGs, no alpha.
Run from the repo root: python3 Tools/draw_icon.py  (needs Pillow). Colours match the Hub page
(roadmap/DESIGN.md in calendar-mcp): bg #0F1014, centre #EEF0F5, top node blue #3D7BFF,
lower nodes #8B8F99, spokes #33363E."""
import math
import os
from PIL import Image, ImageDraw

S, K = 1024, 4                      # final size, supersampling
BG, CENTRE, TOP, LOW, SPOKE = "#0F1014", "#EEF0F5", "#3D7BFF", "#8B8F99", "#33363E"
C = (512, 512)
R_CENTRE, R_NODE, DIST, SPOKE_W = 123, 61, 297, 30


def draw() -> Image.Image:
    im = Image.new("RGB", (S * K, S * K), BG)
    d = ImageDraw.Draw(im)
    nodes = []
    for ang in (-90, 30, 150):       # top, lower right, lower left
        a = math.radians(ang)
        nodes.append((C[0] + DIST * math.cos(a), C[1] + DIST * math.sin(a)))
    for x, y in nodes:
        d.line([(C[0] * K, C[1] * K), (x * K, y * K)], fill=SPOKE, width=SPOKE_W * K)
    circle = lambda x, y, r, col: d.ellipse([(x - r) * K, (y - r) * K, (x + r) * K, (y + r) * K], fill=col)
    circle(*C, R_CENTRE, CENTRE)
    circle(*nodes[0], R_NODE, TOP)
    circle(*nodes[1], R_NODE, LOW)
    circle(*nodes[2], R_NODE, LOW)
    return im.resize((S, S), Image.LANCZOS)


if __name__ == "__main__":
    root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Hub", "Assets.xcassets")
    im = draw()
    for p in ("AppIcon.appiconset/icon-1024.png", "Logo.imageset/logo.png"):
        im.save(os.path.join(root, p), optimize=True)
        print("wrote", p)
