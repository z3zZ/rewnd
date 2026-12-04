"""Builds AppIcon.appiconset for the Apple app from the rewnd logo geometry (assets/logo.svg)."""
import json, sys
from pathlib import Path
from PIL import Image, ImageDraw

BG = (10, 10, 10, 255)
MAG = (245, 39, 152, 255)
SS = 4

def chevrons(d, box_x, box_y, box):
    k = box / 24.0
    w = 2.6 * k
    for fx in (11, 19):
        pts = [(box_x + fx * k, box_y + 6 * k), (box_x + (fx - 6) * k, box_y + 12 * k), (box_x + fx * k, box_y + 18 * k)]
        d.line(pts, fill=MAG, width=round(w), joint="curve")
        for (x, y) in (pts[0], pts[2]):
            d.ellipse([x - w / 2, y - w / 2, x + w / 2, y + w / 2], fill=MAG)

def ios(size=1024):
    S = size * SS
    im = Image.new("RGBA", (S, S), BG)
    d = ImageDraw.Draw(im)
    box = S * 0.62
    chevrons(d, (S - box) / 2, (S - box) / 2, box)
    return im.resize((size, size), Image.LANCZOS).convert("RGB")

def mac(size=1024):
    S = 1024 * SS
    im = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    inset = 100 * SS
    d.rounded_rectangle([inset, inset, S - inset, S - inset], radius=185 * SS, fill=BG)
    box = (S - 2 * inset) * 0.62
    chevrons(d, (S - box) / 2, (S - box) / 2, box)
    return im.resize((size, size), Image.LANCZOS)

out = Path(sys.argv[1]); out.mkdir(parents=True, exist_ok=True)
images = []
ios().save(out / "ios-1024.png")
images.append({"filename": "ios-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"})
for pt in (16, 32, 128, 256, 512):
    for scale in (1, 2):
        px = pt * scale
        name = f"mac-{pt}@{scale}x.png"
        mac(px).save(out / name)
        images.append({"filename": name, "idiom": "mac", "scale": f"{scale}x", "size": f"{pt}x{pt}"})
(out / "Contents.json").write_text(json.dumps({"images": images, "info": {"author": "xcode", "version": 1}}, indent=2))
