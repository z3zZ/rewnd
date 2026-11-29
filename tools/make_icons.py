"""Regenerate every app icon from the one source, rewnd/assets/logo.svg.

    python tools/make_icons.py

The source is the rewnd.dev mark (a magenta double chevron). The app icon is that mark on a
black rounded square. Written out:

    rewnd/assets/icon.svg                  the composed icon, scalable (Linux "scalable" icon)
    rewnd/assets/icons/app/rewnd-N.png     16 … 512 px: the window/taskbar icon, and Linux hicolor sizes
    rewnd/assets/rewnd.png                 256 px
    rewnd/assets/rewnd.ico                 16 … 256 px, for the Windows build

Needs PySide6 (QtSvg) and Pillow, both already requirements of the app. Don't edit the outputs
by hand: change logo.svg (or the constants here) and run this again.
"""
import io
import re
import sys
from pathlib import Path

from PIL import Image
from PySide6.QtCore import QBuffer, QByteArray, QIODevice, Qt
from PySide6.QtGui import QGuiApplication, QImage, QPainter
from PySide6.QtSvg import QSvgRenderer

ASSETS = Path(__file__).resolve().parent.parent / "rewnd" / "assets"
TILE = "#0A0A0A"         # the rewnd.dev background black
CANVAS = 256             # icon.svg units
RADIUS = 56              # corner radius of the square
MARK = 168               # size of the 24-unit mark inside the square
PNG_SIZES = (16, 24, 32, 48, 64, 128, 256, 512)
ICO_SIZES = (16, 24, 32, 48, 64, 128, 256)


def compose(logo_svg):
    """The icon as one SVG: the tile, then logo.svg's own root attributes and paths, scaled up."""
    m = re.search(r"<svg\b([^>]*)>(.*)</svg>", logo_svg, re.S)
    attrs, body = m.group(1), m.group(2).strip()
    style = " ".join(re.findall(r'\b(?:fill|stroke|stroke-width|stroke-linecap|stroke-linejoin)="[^"]*"', attrs))
    box = float(re.search(r'viewBox="0 0 ([\d.]+)', attrs).group(1))
    off = (CANVAS - MARK) / 2
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {CANVAS} {CANVAS}">'
            f'<rect width="{CANVAS}" height="{CANVAS}" rx="{RADIUS}" fill="{TILE}"/>'
            f'<g transform="translate({off:g} {off:g}) scale({MARK / box:g})" {style}>{body}</g></svg>\n')


def render(svg, size):
    img = QImage(size, size, QImage.Format_ARGB32)
    img.fill(Qt.transparent)
    p = QPainter(img)
    p.setRenderHint(QPainter.Antialiasing)
    QSvgRenderer(QByteArray(svg.encode("utf-8"))).render(p)
    p.end()
    buf = QBuffer()
    buf.open(QIODevice.WriteOnly)
    img.save(buf, "PNG")
    return bytes(buf.data())


def main():
    app = QGuiApplication.instance() or QGuiApplication(sys.argv[:1] + ["-platform", "offscreen"])
    icon_svg = compose((ASSETS / "logo.svg").read_text(encoding="utf-8"))
    (ASSETS / "icon.svg").write_text(icon_svg, encoding="utf-8", newline="\n")
    out = ASSETS / "icons" / "app"
    out.mkdir(parents=True, exist_ok=True)
    pngs = {n: render(icon_svg, n) for n in PNG_SIZES}
    for n, data in pngs.items():
        (out / f"rewnd-{n}.png").write_bytes(data)
    (ASSETS / "rewnd.png").write_bytes(pngs[256])
    # Each size is rendered from the vector on its own, then packed, so small sizes stay crisp.
    frames = [Image.open(io.BytesIO(pngs[n])).convert("RGBA") for n in ICO_SIZES]
    frames[-1].save(ASSETS / "rewnd.ico", format="ICO", sizes=[(n, n) for n in ICO_SIZES],
                    append_images=frames[:-1])
    print(f"wrote icon.svg, rewnd.png, rewnd.ico and {len(pngs)} PNGs to {ASSETS}")
    del app


if __name__ == "__main__":
    main()
