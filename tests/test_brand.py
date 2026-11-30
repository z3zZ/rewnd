"""The rewnd.dev palette, bundled fonts, the logo and icons, and the one-time colour migration."""
import json
import os
import re
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from rewnd import config, imaging

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
ROOT = Path(__file__).resolve().parent.parent
ASSETS = ROOT / "rewnd" / "assets"
MAGENTA = "#F52798"
LIME = "#C8F135"


def save_old(tmp_path, **sections):
    """A config file as v1.2.0 wrote it: no config_version."""
    path = tmp_path / "config.json"
    path.write_text(json.dumps(sections), encoding="utf-8")
    return path


# ---------- defaults ----------

def test_defaults_are_the_brand_magenta():
    d = config.defaults()
    assert d["ui"]["accent"] == d["overlay"]["accent"] == d["overlay"]["text_color"] == MAGENTA
    assert d["ui"]["theme"] == "black"


def test_no_old_green_left_in_the_code():
    """The lime may appear only where it is named on purpose: the migration, the preset, tests."""
    allowed = {"rewnd/config.py", "rewnd/ui/theme.py"}
    hits = []
    for f in list((ROOT / "rewnd").rglob("*.py")) + [ROOT / "README.md", ROOT / "build.py"]:
        text = f.read_text(encoding="utf-8")
        if re.search(r"C8F135|200,\s*241,\s*53|\blime\b", text, re.I):
            hits.append(f.relative_to(ROOT).as_posix())
    assert set(hits) <= allowed, hits


# ---------- saved colours: migrate the old default once, leave everything else ----------

def test_old_default_lime_becomes_magenta(tmp_path):
    path = save_old(tmp_path, ui={"theme": "black", "accent": LIME},
                    overlay={"accent": "#c8f135", "text_color": LIME})
    cfg = config.load(path)
    assert cfg["ui"]["accent"] == MAGENTA
    assert cfg["overlay"]["accent"] == MAGENTA and cfg["overlay"]["text_color"] == MAGENTA
    assert json.loads(path.read_text(encoding="utf-8"))["ui"]["accent"] == LIME   # loading doesn't write


def test_custom_colours_are_left_alone(tmp_path):
    path = save_old(tmp_path, ui={"theme": "light", "accent": "#36A9F2"},
                    overlay={"accent": "#FF5500", "text_color": "#FFFFFF"})
    cfg = config.load(path)
    assert cfg["ui"] == dict(config.DEFAULTS["ui"], theme="light", accent="#36A9F2")
    assert cfg["overlay"]["accent"] == "#FF5500" and cfg["overlay"]["text_color"] == "#FFFFFF"


def test_each_colour_is_judged_on_its_own(tmp_path):
    """A custom app accent with untouched lime overlays: only the overlays move."""
    path = save_old(tmp_path, ui={"accent": "#7C6FE8"}, overlay={"accent": LIME, "text_color": "#FFFFFF"})
    cfg = config.load(path)
    assert cfg["ui"]["accent"] == "#7C6FE8"
    assert cfg["overlay"]["accent"] == MAGENTA and cfg["overlay"]["text_color"] == "#FFFFFF"


def test_lime_chosen_after_the_update_is_kept(tmp_path):
    """Once a config has been saved by this version, lime is a choice and stays."""
    path = save_old(tmp_path, ui={"accent": LIME})
    cfg = config.load(path)
    cfg["ui"]["accent"] = LIME            # the user picks the "klokd lime" preset again
    cfg["overlay"]["accent"] = LIME
    config.save(cfg, path)
    again = config.load(path)
    assert again["ui"]["accent"] == LIME and again["overlay"]["accent"] == LIME
    assert again["config_version"] == config.CONFIG_VERSION


def test_migration_keeps_every_other_setting(tmp_path):
    src = json.loads((ROOT / "tests" / "fixtures" / "config_v1.1.0_linux.json").read_text(encoding="utf-8"))
    src["ui"]["accent"] = LIME
    path = save_old(tmp_path, **src)
    cfg = config.load(path)
    for section, values in src.items():
        expect = dict(values, accent=MAGENTA) if section == "ui" else values
        # settings added since v1.1.0 arrive with their defaults; everything saved is kept
        assert {k: cfg[section][k] for k in expect} == expect, section


def test_damaged_or_odd_configs_still_load(tmp_path):
    for body in ('{"ui": "nope", "overlay": [1, 2], "exposure_schedule": 7, "config_version": "x"}',
                 '{"config_version": 99, "ui": {"accent": "#C8F135"}}', "not json", "[]", "{}"):
        path = tmp_path / "config.json"
        path.write_text(body, encoding="utf-8")
        cfg = config.load(path)
        assert set(cfg) == set(config.DEFAULTS)
    # a file from a newer version than this one is not "migrated" backwards
    path.write_text('{"config_version": 99, "ui": {"accent": "#C8F135"}}', encoding="utf-8")
    assert config.load(path)["ui"]["accent"] == LIME


# ---------- theme ----------

def test_black_theme_uses_the_rewnd_dev_tokens():
    from rewnd.ui import theme
    theme.apply("black")
    assert (theme.BASE, theme.SURFACE, theme.RAISED) == ("#0A0A0A", "#111111", "#181818")
    assert (theme.BORDER, theme.HOVER_EDGE) == ("#202020", "#2C2C2C")
    assert (theme.TEXT, theme.TEXT_2, theme.TEXT_DIM) == ("#F2F4F7", "#B8BDC6", "#8A909A")
    assert theme.ACCENT == MAGENTA.lower() and theme.ACCENT_TEXT == MAGENTA.lower()
    css = theme.stylesheet()
    primary = re.search(r"QPushButton#Primary \{\{?([^}]*)\}", css).group(1)
    assert "background: #D6197F" in primary and "color: #FFFFFF" in primary     # accent-fill, white text
    assert re.search(r"QLineEdit:focus[^{]*\{ border-color: #f52798", css)       # focus ring
    assert '"Atkinson Hyperlegible Next", "system-ui", "Segoe UI"' in css
    assert "Inter" not in css and LIME not in css.upper()


def test_custom_accent_still_fills_primary_buttons_readably():
    from rewnd.ui import theme
    theme.apply("black", LIME)
    assert theme.PRIMARY == LIME.lower() and theme.ON_ACCENT == "#000000"
    theme.apply("black", "#7C6FE8")
    assert theme.PRIMARY == "#7c6fe8" and theme.ON_ACCENT == "#FFFFFF"
    theme.apply("black")


def test_fonts_are_bundled_and_load_offline():
    from PySide6.QtGui import QFontDatabase
    from PySide6.QtWidgets import QApplication
    from rewnd.ui import theme
    app = QApplication.instance() or QApplication([])
    theme.load_fonts()
    families = set(QFontDatabase.families())
    assert {"Atkinson Hyperlegible Next", "JetBrains Mono"} <= families
    for name in imaging.FONT_FILES.values():
        assert (ASSETS / "fonts" / name).is_file(), name
    assert not list((ASSETS / "fonts").glob("Inter*"))
    assert (ASSETS / "fonts" / "AtkinsonHyperlegibleNext-OFL.txt").is_file()
    assert theme.ui_font().families()[0] == "Atkinson Hyperlegible Next"
    del app


# ---------- logo and icons ----------

def test_logo_source_is_the_rewnd_dev_mark():
    svg = (ASSETS / "logo.svg").read_text(encoding="utf-8")
    for part in ('viewBox="0 0 24 24"', 'fill="none"', 'stroke="#F52798"', 'stroke-width="2.6"',
                 'stroke-linecap="round"', 'stroke-linejoin="round"', 'd="M11 6l-6 6 6 6"', 'd="M19 6l-6 6 6 6"'):
        assert part in svg, part
    from rewnd.ui import theme
    assert theme.LOGO_CHEVRONS == (((11, 6), (5, 12), (11, 18)), ((19, 6), (13, 12), (19, 18)))
    assert theme.LOGO_STROKE == 2.6 and theme.LOGO_BOX == 24


def is_magenta(px):
    return abs(px[0] - 245) < 40 and px[1] < 90 and abs(px[2] - 152) < 50 and px[3] > 200


def is_black(px):
    return max(px[:3]) < 24 and px[3] > 200


def check_icon(im):
    """Magenta mark on a black rounded square: transparent corners, black between and around the
    chevrons, magenta at both chevron points."""
    im = im.convert("RGBA")
    n = im.size[0]
    at = lambda x, y: im.getpixel((min(n - 1, int(x * n)), min(n - 1, int(y * n))))  # noqa: E731
    assert at(0, 0)[3] == 0 and at(0.999, 0.999)[3] == 0                # rounded corners
    assert is_black(at(0.5, 0.06)) and is_black(at(0.06, 0.5))          # the tile
    # chevron points sit at x=5 and x=13 of the 24 box, which is scaled 7x and offset 44 in 256
    assert is_magenta(at((44 + 5.6 * 7) / 256, 0.5)), at((44 + 5.6 * 7) / 256, 0.5)
    assert is_magenta(at((44 + 13.6 * 7) / 256, 0.5))
    assert not is_magenta(at((44 + 9.5 * 7) / 256, 0.5)) or n < 32      # the gap between the two


def test_every_icon_is_regenerated_from_the_source():
    sizes = (16, 24, 32, 48, 64, 128, 256, 512)
    for n in sizes:
        im = Image.open(ASSETS / "icons" / "app" / f"rewnd-{n}.png")
        assert im.size == (n, n)
        check_icon(im)
    check_icon(Image.open(ASSETS / "rewnd.png"))
    ico = Image.open(ASSETS / "rewnd.ico")
    assert sorted(ico.info["sizes"]) == [(n, n) for n in sizes[:-1]]
    for size in ico.info["sizes"]:
        frame = Image.open(ASSETS / "rewnd.ico")
        frame.size = size
        frame.load()
        check_icon(frame)
    icon_svg = (ASSETS / "icon.svg").read_text(encoding="utf-8")
    assert 'fill="#0A0A0A"' in icon_svg and 'stroke="#F52798"' in icon_svg
    assert 'd="M11 6l-6 6 6 6"' in icon_svg and 'd="M19 6l-6 6 6 6"' in icon_svg


def test_icons_on_disk_match_what_the_script_makes(tmp_path, monkeypatch):
    """Nobody hand-edited an icon: running tools/make_icons.py reproduces the committed files."""
    import importlib.util
    import shutil
    spec = importlib.util.spec_from_file_location("make_icons", ROOT / "tools" / "make_icons.py")
    mk = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mk)
    out = tmp_path / "assets"
    out.mkdir()
    shutil.copy(ASSETS / "logo.svg", out / "logo.svg")
    monkeypatch.setattr(mk, "ASSETS", out)
    mk.main()
    assert (out / "icon.svg").read_text(encoding="utf-8") == (ASSETS / "icon.svg").read_text(encoding="utf-8")
    for n in (16, 48, 256, 512):
        a = np.asarray(Image.open(out / "icons" / "app" / f"rewnd-{n}.png").convert("RGBA"), dtype=int)
        b = np.asarray(Image.open(ASSETS / "icons" / "app" / f"rewnd-{n}.png").convert("RGBA"), dtype=int)
        assert np.abs(a - b).max() <= 2, n


def test_window_icon_uses_the_generated_files():
    from PySide6.QtWidgets import QApplication
    from rewnd.ui import theme
    app = QApplication.instance() or QApplication([])
    ico = theme.app_icon()
    assert not ico.isNull()
    assert {s.width() for s in ico.availableSizes()} >= {16, 32, 48, 256}
    del app


# ---------- the watermark and overlays in the video ----------

def overlay_pixels(ov, size=(1920, 1080)):
    img = np.zeros((size[0], size[1], 3), np.uint8)
    imaging.draw_overlays(img, ov, elapsed=61)
    return img


def count(img, rgb, tol=40):
    b, g, r = (img[..., i].astype(int) for i in range(3))
    return int(((abs(r - rgb[0]) < tol) & (abs(g - rgb[1]) < tol) & (abs(b - rgb[2]) < tol)).sum())


@pytest.mark.parametrize("size", [(1080, 1920), (1920, 1080)])   # landscape, and the vertical TikTok export
def test_default_watermark_and_overlays_are_magenta_not_lime(size):
    ov = dict(config.defaults()["overlay"], timer=True, clock=False, watermark=True, text="deep work")
    img = overlay_pixels(ov, size)
    assert count(img, (245, 39, 152)) > 1500
    assert count(img, (200, 241, 53)) == 0


def test_overlay_fallback_colour_is_magenta():
    """An overlay dict with no colours at all (a hand-edited or very old session) draws in magenta."""
    img = overlay_pixels({"timer": True, "watermark": True})
    assert count(img, (245, 39, 152)) > 1500 and count(img, (200, 241, 53)) == 0
    assert imaging.hex_rgb("nonsense") == (245, 39, 152)


def test_saved_custom_overlay_colour_still_draws_as_saved():
    ov = dict(config.defaults()["overlay"], timer=True, watermark=True, accent=LIME, text_color=LIME)
    img = overlay_pixels(ov)
    assert count(img, (200, 241, 53)) > 1500 and count(img, (245, 39, 152)) == 0
