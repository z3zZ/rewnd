"""Frame pipeline shared by the live preview and the exporter.

Frames are saved raw. Orientation, colour, framing and overlays are applied here, so a
session can be re-exported with different settings without recapturing anything.
"""

from datetime import datetime
from functools import lru_cache
from pathlib import Path

import cv2
import numpy as np
from PIL import Image, ImageDraw, ImageFont

from rewnd.config import ASPECTS

FONT_DIR = Path(__file__).parent / "assets" / "fonts"
FONT_FILES = {
    "mono": "JetBrainsMono-Bold.ttf",
    "sans": "AtkinsonHyperlegibleNext-SemiBold.ttf",
    "sans-bold": "AtkinsonHyperlegibleNext-Bold.ttf",
}


# ---------- exposure, orientation and colour ----------

@lru_cache(maxsize=256)
def _ev_lut(ev_milli):
    """Gain for an exposure change in stops, in linear light (JPEG values are ~gamma 2.2)."""
    k = 2.0 ** (ev_milli / 1000.0 / 2.2)
    return np.clip(np.arange(256, dtype=np.float32) * k, 0, 255).astype(np.uint8)


def compensate(img, ev):
    """Brighten or darken by ev stops. Used for the fraction of a stop the camera couldn't set."""
    try:
        ev = float(ev or 0)
    except (TypeError, ValueError):
        return img
    if not np.isfinite(ev):
        return img
    ev = int(round(ev * 1000))
    if abs(ev) < 5:
        return img
    return cv2.LUT(img, _ev_lut(max(-2000, min(2000, ev))))


def orient(img, look):
    rot = int(look.get("rotate", 0)) % 360
    if rot == 90:
        img = cv2.rotate(img, cv2.ROTATE_90_CLOCKWISE)
    elif rot == 180:
        img = cv2.rotate(img, cv2.ROTATE_180)
    elif rot == 270:
        img = cv2.rotate(img, cv2.ROTATE_90_COUNTERCLOCKWISE)
    if look.get("mirror"):
        img = cv2.flip(img, 1)
    if look.get("flip"):
        img = cv2.flip(img, 0)
    return img


@lru_cache(maxsize=64)
def _tone_lut(brightness, contrast):
    x = np.arange(256, dtype=np.float32)
    c = 1.0 + contrast / 100.0          # 0..2
    x = (x - 128.0) * c + 128.0 + brightness * 1.28
    return np.clip(x, 0, 255).astype(np.uint8)


def adjust(img, look):
    b = int(look.get("brightness", 0))
    c = int(look.get("contrast", 0))
    s = int(look.get("saturation", 0))
    w = int(look.get("warmth", 0))
    if b or c:
        img = cv2.LUT(img, _tone_lut(b, c))
    if s:
        hsv = cv2.cvtColor(img, cv2.COLOR_BGR2HSV).astype(np.float32)
        hsv[..., 1] = np.clip(hsv[..., 1] * (1.0 + s / 100.0), 0, 255)
        img = cv2.cvtColor(hsv.astype(np.uint8), cv2.COLOR_HSV2BGR)
    if w:
        shift = w * 0.4
        img = img.astype(np.int16)
        img[..., 2] += int(shift)       # red
        img[..., 0] -= int(shift)       # blue
        img = np.clip(img, 0, 255).astype(np.uint8)
    return img


# ---------- framing ----------

def _even(n):
    n = int(round(n))
    return max(2, n - (n % 2))


def output_size(src_w, src_h, aspect="original", size=1080):
    """Final (w, h) of the exported video for a source frame (after orientation)."""
    ratio = ASPECTS.get(aspect)
    if ratio is None:
        w, h = src_w, src_h
    else:
        r = ratio[0] / ratio[1]
        if src_w / src_h > r:
            h = src_h
            w = h * r
        else:
            w = src_w
            h = w / r
    if size:
        short = min(w, h)
        k = size / short
        if k < 1 or ratio is not None:
            w, h = w * k, h * k
    return _even(w), _even(h)


BLUR_SHRINK = 8


def frame_to(img, out_w, out_h, fit="crop", offset=0.0):
    """Fill an out_w x out_h canvas from img, either by cropping or by fitting with a blurred fill."""
    sh, sw = img.shape[:2]
    target = out_w / out_h
    src = sw / sh

    def cover(image, w=out_w, h=out_h):
        ih, iw = image.shape[:2]
        if iw / ih > target:
            cw = int(round(ih * target))
            slack = iw - cw
            x0 = int(round(slack / 2 + offset * slack / 2))
            x0 = max(0, min(slack, x0))
            image = image[:, x0:x0 + cw]
        else:
            ch = int(round(iw / target))
            slack = ih - ch
            y0 = int(round(slack / 2 + offset * slack / 2))
            y0 = max(0, min(slack, y0))
            image = image[y0:y0 + ch, :]
        interp = cv2.INTER_AREA if image.shape[1] > w else cv2.INTER_LINEAR
        return cv2.resize(image, (w, h), interpolation=interp)

    if fit != "blur" or abs(src - target) < 0.01:
        return cover(img)

    # The fill is blurred until no detail is left, so it is built at 1/8 size and scaled up:
    # the same picture for a tiny fraction of the work a full-size blur takes on every shot.
    bw, bh = max(8, out_w // BLUR_SHRINK), max(8, out_h // BLUR_SHRINK)
    small = cv2.resize(img, (max(8, sw // 8), max(8, sh // 8)), interpolation=cv2.INTER_AREA)
    bg = cv2.GaussianBlur(cover(small, bw, bh), (0, 0), sigmaX=max(bw, bh) / 40)
    bg = cv2.resize(bg, (out_w, out_h), interpolation=cv2.INTER_CUBIC)
    bg = cv2.convertScaleAbs(bg, alpha=0.55)

    k = min(out_w / sw, out_h / sh)
    fw, fh = max(2, int(round(sw * k))), max(2, int(round(sh * k)))
    interp = cv2.INTER_AREA if k < 1 else cv2.INTER_LINEAR
    fg = cv2.resize(img, (fw, fh), interpolation=interp)
    x0, y0 = (out_w - fw) // 2, (out_h - fh) // 2
    bg[y0:y0 + fh, x0:x0 + fw] = fg
    return bg


# ---------- overlays ----------

@lru_cache(maxsize=32)
def font(kind, px):
    path = FONT_DIR / FONT_FILES[kind]
    try:
        return ImageFont.truetype(str(path), max(6, int(px)))
    except OSError:
        return ImageFont.load_default()


BRAND_ACCENT = "#F52798"   # rewnd.dev magenta, the default overlay colour (config.BRAND_ACCENT)


def hex_rgb(h, fallback=(245, 39, 152)):
    try:
        h = h.lstrip("#")
        return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))
    except Exception:
        return fallback


def format_elapsed(seconds):
    seconds = max(0, int(seconds))
    h, rem = divmod(seconds, 3600)
    m, s = divmod(rem, 60)
    return f"{h:02d}:{m:02d}:{s:02d}"


@lru_cache(maxsize=256)
def _pill(text, kind, px, accent, opacity, dot=False, rewind_icon=False, wordmark=False, alpha=255, ink=None):
    ink = ink or accent
    f = font(kind, px)
    pad_x, pad_y = px * 0.62, px * 0.38
    left, top, right, bottom = f.getbbox(text)
    tw = right - left
    icon_w = 0
    if dot:
        icon_w = px * 0.95
    if rewind_icon:
        icon_w = px * 1.15
    w = int(tw + pad_x * 2 + icon_w)
    h = int(px + pad_y * 2)
    im = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    d.rounded_rectangle([0, 0, w - 1, h - 1], radius=h / 2, fill=(0, 0, 0, int(255 * opacity)))
    x = pad_x
    cy = h / 2
    if dot:
        r = px * 0.22
        d.ellipse([x, cy - r, x + 2 * r, cy + r], fill=accent + (alpha,))
        x += icon_w
    if rewind_icon:  # the rewnd.dev double chevron, in the proportions of assets/logo.svg (24 box)
        k = px * 1.1 / 24.0
        lw = max(2, round(2.6 * k))
        for first_x in (11, 19):
            pts = [(x + (first_x - 3) * k, cy - 6 * k), (x + (first_x - 9) * k, cy), (x + (first_x - 3) * k, cy + 6 * k)]
            d.line(pts, fill=accent + (alpha,), width=lw, joint="curve")
            for (px_, py_) in (pts[0], pts[2]):
                d.ellipse([px_ - lw / 2, py_ - lw / 2, px_ + lw / 2, py_ + lw / 2], fill=accent + (alpha,))
        x += icon_w
    ty = (h - (bottom + top)) / 2
    if wordmark:  # "rewnd" with the vowel in the accent colour
        for part, col in (("r", ink), ("e", accent), ("wnd", ink)):
            d.text((x - left, ty), part, font=f, fill=col + (alpha,))
            x += f.getlength(part)
        return im
    d.text((x - left, ty), text, font=f, fill=ink + (alpha,))
    return im


@lru_cache(maxsize=256)
def _pill_layers(*args, **kw):
    """A pill ready to composite: its colour as BGR and its alpha, both uint16."""
    rgba = np.asarray(_pill(*args, **kw))
    return rgba[..., 2::-1].astype(np.uint16), rgba[..., 3:4].astype(np.uint16)


# Where TikTok, Reels and Shorts draw their own interface over a 9:16 video, as a share of the
# frame: tabs and search along the top, the caption and sound at the bottom, the like, comment
# and share buttons down the right. Overlays kept inside these are never covered.
SOCIAL_SAFE = {"top": 0.13, "bottom": 0.22, "left": 0.055, "right": 0.15}
MAX_INSET = 0.35


def overlay_margins(W, H, ov):
    """Distance of the overlays from each edge of a W x H frame, in pixels."""
    edge = int(min(W, H) * 0.035)
    m = {side: edge for side in SOCIAL_SAFE}
    if ov.get("safe_area") == "social" and H >= W * 1.6:   # only tall videos get app chrome on top
        for side, share in SOCIAL_SAFE.items():
            m[side] = max(edge, int(round((H if side in ("top", "bottom") else W) * share)))
    try:
        inset = min(MAX_INSET, max(0.0, float(ov.get("inset", 0) or 0)))
    except (TypeError, ValueError):
        inset = 0.0
    m["top"] += int(round(H * inset))
    m["bottom"] += int(round(H * inset))
    return m


def _anchor(pos, w, h, W, H, m):
    vert, horiz = pos.split("-")
    if horiz == "left":
        x = m["left"]
    elif horiz == "right":
        x = W - w - m["right"]
    else:
        x = (W - w) // 2
    # A pill too wide for the space between the side margins gives up the left one first, so a
    # long caption slides towards the edge instead of running under the buttons or off the frame.
    edge = int(min(W, H) * 0.035)
    x = min(x, W - w - m["right"])
    x = max(x, min(edge, max(0, (W - w) // 2)))
    y = m["top"] if vert == "top" else H - h - m["bottom"]
    return int(x), int(y)


def overlay_items(ov, elapsed, wall):
    """List of (position, pill-kwargs) for the enabled overlay elements, in stacking order."""
    items = []
    if ov.get("timer"):
        items.append((ov.get("timer_position", "top-left"),
                      dict(text=format_elapsed(elapsed), kind="mono", dot=True)))
    if ov.get("clock"):
        stamp = wall.strftime("%a %d %b · %H:%M") if wall else ""
        items.append((ov.get("clock_position", "top-right"), dict(text=stamp, kind="mono", dot=True)))
    if ov.get("text"):
        items.append((ov.get("text_position", "bottom-left"), dict(text=ov["text"], kind="sans", dot=True)))
    if ov.get("watermark"):
        items.append((ov.get("watermark_position", "bottom-right"),
                      dict(text="rewnd", kind="mono", rewind_icon=True, wordmark=True, small=True)))
    return items


def draw_overlays(img, ov, elapsed=0.0, wall=None):
    """Composite overlay pills onto a BGR frame (in place) and return it."""
    items = overlay_items(ov, elapsed, wall)
    if not items:
        return img
    H, W = img.shape[:2]
    short = min(W, H)
    base = short * 0.042 * float(ov.get("scale", 1.0))
    margins = overlay_margins(W, H, ov)
    gap = int(base * 0.35)
    accent = hex_rgb(ov.get("accent", BRAND_ACCENT))
    ink = hex_rgb(ov.get("text_color") or ov.get("accent", BRAND_ACCENT))
    opacity = float(ov.get("pill_opacity", 0.55))

    stacks = {}
    for pos, kw in items:
        small = kw.pop("small", False)
        px = base * (0.72 if small else 1.0)
        layers = _pill_layers(kw.pop("text"), kw.pop("kind"), px, accent, opacity, ink=ink, **kw)
        stacks.setdefault(pos, []).append(layers)

    # Pills are small, so only the pixels under each one are touched, not the whole frame.
    for pos, pills in stacks.items():
        offset = 0
        ordered = pills if pos.startswith("top") else list(reversed(pills))
        for bgr, alpha in ordered:
            h, w = alpha.shape[:2]
            x, y = _anchor(pos, w, h, W, H, margins)
            y = y + offset if pos.startswith("top") else y - offset
            offset += h + gap
            x, y = max(0, x), max(0, y)
            w, h = min(w, W - x), min(h, H - y)
            if w <= 0 or h <= 0:
                continue
            a = alpha[:h, :w]
            under = img[y:y + h, x:x + w]
            under[:] = ((under * (255 - a) + bgr[:h, :w] * a + 127) // 255).astype(np.uint8)
    return img


# ---------- full pipeline ----------

def render(raw, look, exp, ov, elapsed=0.0, wall=None, size=None, overlays=True, ev=0.0):
    """Raw camera frame -> finished output frame, exactly as it will appear in the video."""
    img = orient(compensate(raw, ev), look)
    img = adjust(img, look)
    h, w = img.shape[:2]
    out_w, out_h = output_size(w, h, exp.get("aspect", "original"),
                               exp.get("size", 1080) if size is None else size)
    img = frame_to(img, out_w, out_h, exp.get("fit", "crop"), float(exp.get("crop_offset", 0.0)))
    if overlays:
        draw_overlays(img, ov, elapsed, wall)
    return img


def wall_time(ts):
    return datetime.fromtimestamp(ts) if ts else None
