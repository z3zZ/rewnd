"""Settings: one nested dict with defaults, saved as JSON in the platform's config folder."""

import copy
import json
import os
import sys
from pathlib import Path


def config_dir() -> Path:
    if sys.platform.startswith("win"):
        base = Path(os.environ.get("APPDATA", Path.home() / "AppData" / "Roaming"))
    elif sys.platform == "darwin":
        base = Path.home() / "Library" / "Application Support"
    else:
        base = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config"))
    return base / "rewnd"


CONFIG_PATH = config_dir() / "config.json"
LEGACY_CONFIG_PATH = Path.home() / ".config" / "timelapse-app" / "config.json"

ASPECTS = {
    "original": None,
    "16:9": (16, 9),
    "9:16": (9, 16),
    "1:1": (1, 1),
    "4:5": (4, 5),
}
POSITIONS = ["top-left", "top-right", "bottom-left", "bottom-right", "top-center", "bottom-center"]

CONFIG_VERSION = 2                   # bumped when load() has to migrate older files, see _migrate
OLD_ACCENT = "#C8F135"               # the lime default up to v1.2.0
BRAND_ACCENT = "#F52798"             # rewnd.dev magenta

DEFAULTS = {
    "config_version": CONFIG_VERSION,
    "capture": {
        "camera": None,              # camera id string, see camera.list_cameras()
        "resolution": None,          # "1920x1080"; None = best available
        "interval": 10.0,            # seconds between shots
        "output_root": str(Path.home() / "Timelapses"),
        "jpeg_quality": 95,
        "auto_stop_minutes": 0,      # 0 = never
        "keep_awake": True,
        "auto_export": True,         # export a video as soon as you stop
    },
    "camera": {
        "autofocus": True,
        "focus": None,               # manual focus, 0..100 across the camera's range; None = lock where it is
        "exposure_mode": "protect",  # auto | protect (stop bright screens/windows blowing out) | manual
                                     # | scheduled (by time of day, see exposure_schedule)
        "exposure": None,            # manual exposure, 0..100 across the camera's range; None = start from current
        "hdr": False,                # fuse 2-3 exposures per frame (needs a few seconds between shots)
        "low_light": False,
        "mjpeg": True,               # ask the camera for MJPG: less USB bandwidth, more stable on hubs/extenders
    },
    "exposure_schedule": {           # the "scheduled" exposure mode, see schedule.py. Values in stops (2**v s)
        "mode": "day",               # day (first profile is the day window, night is everything else)
                                     # | fixed (each profile's own window) | sun (day profile sunrise→sunset)
        "profiles": [{"name": "day", "start": "08:00", "end": "16:00", "value": -7.0}],
        "night_value": -4.0,         # used outside every window
        "sun_profile": 0,            # sun mode: which profile runs between sunrise and sunset
        "ease_minutes": 25.0,        # how long a switch takes
        "location": {"source": "system", "query": "", "lat": None, "lon": None, "label": ""},
    },
    "look": {
        "mirror": False,
        "flip": False,
        "rotate": 0,                 # 0/90/180/270 clockwise
        "brightness": 0,             # -100..100
        "contrast": 0,               # -100..100
        "saturation": 0,             # -100..100
        "warmth": 0,                 # -100..100
    },
    "overlay": {
        "timer": True,
        "timer_position": "top-left",
        "clock": False,
        "clock_position": "top-right",
        "text": "",
        "text_position": "bottom-left",
        "watermark": True,
        "watermark_position": "bottom-right",
        "scale": 1.0,                # overlay size multiplier
        "accent": BRAND_ACCENT,      # primary: dots and icons
        "text_color": BRAND_ACCENT,  # secondary: overlay text
        "pill_opacity": 0.55,
        "safe_area": "off",          # off | social: keep clear of TikTok/Reels/Shorts interface on 9:16
        "inset": 0.0,                # extra distance from the top and bottom, as a share of the height
    },
    "export": {
        "aspect": "original",
        "fit": "crop",               # crop | blur (fit inside, blurred fill behind)
        "crop_offset": 0.0,          # -1..1, slides the crop window along the long axis
        "length_mode": "target",     # target | fps
        "target_seconds": 30.0,
        "fps": 30,                   # output video frame rate
        "size": 1080,                # short side in pixels (1080 = 1080p); 0 = keep source size
        "quality": "high",           # high | balanced | small
        "deflicker": True,
        "smooth": "off",             # smooth motion: off | light | strong (blends neighbouring shots)
        "hold_end": 1.5,             # seconds to hold the final frame
    },
    "ui": {
        "theme": "black",            # black | light | aero
        "accent": BRAND_ACCENT,
        "check_updates": True,       # look for a newer release on GitHub at launch
        "skip_version": "",          # a release the user chose to skip
    },
}


def _merge(base: dict, override: dict) -> dict:
    out = copy.deepcopy(base)
    for k, v in (override or {}).items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _merge(out[k], v)
        elif k in out:
            out[k] = v
    return out


def defaults() -> dict:
    return copy.deepcopy(DEFAULTS)


def load(path: Path = None) -> dict:
    path = path or CONFIG_PATH
    data = {}
    if path.exists():
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            data = {}
    elif path == CONFIG_PATH and LEGACY_CONFIG_PATH.exists():
        try:
            old = json.loads(LEGACY_CONFIG_PATH.read_text(encoding="utf-8"))
            data = {
                "capture": {
                    "interval": old.get("interval", 10.0),
                    "output_root": old.get("output_root", DEFAULTS["capture"]["output_root"]),
                    "resolution": old.get("resolution"),
                },
                "camera": {"low_light": old.get("low_light_boost", False)},
                "export": {"fps": int(old.get("fps", 30)), "length_mode": "fps"},
            }
        except Exception:
            data = {}
    if not isinstance(data, dict):   # a file that parses but isn't a settings object
        data = {}
    _migrate(data)
    return _merge(DEFAULTS, data)


def _migrate(data):
    """Bring a config saved by an older version up to date, in memory. Nothing is written here:
    the file on disk changes only when the app next saves its settings."""
    # Older configs had an auto_exposure on/off toggle; off meant a locked (manual) exposure.
    cam = data.get("camera")
    if isinstance(cam, dict) and "auto_exposure" in cam:
        auto = cam.pop("auto_exposure")
        cam.setdefault("exposure_mode", "protect" if auto else "manual")
    capture = data.get("capture")
    if isinstance(capture, dict) and capture.get("jpeg_quality") == 92:
        capture["jpeg_quality"] = 95   # the old default; raised in 1.1 for sharper frames
    try:
        version = int(data.get("config_version", 1))
    except (TypeError, ValueError):
        version = 1
    if data and version < 2:
        _migrate_v2(data)
    if data:
        data["config_version"] = CONFIG_VERSION


def _migrate_v2(data):
    """v1.2.0 and earlier -> v2. Runs once per config file: the saved config_version stops it
    running again, so a colour or schedule mode the user picks afterwards is never touched.

    * Colours: up to v1.2.0 the lime default was written into every config, so a file holding
      exactly that lime is taken to mean "never changed" and moves to the new magenta default.
      Any other colour is the user's own choice and is left alone.
    * Schedule: a saved schedule with a single window is exactly what the new "day"
      mode does, so it is labelled as such. Its times and values are not changed. Schedules with
      several windows, and sunrise/sunset ones, stay as they are.
    """
    def is_old(v):
        return isinstance(v, str) and v.strip().upper() == OLD_ACCENT

    ui = data.get("ui")
    if isinstance(ui, dict) and is_old(ui.get("accent")):
        ui["accent"] = BRAND_ACCENT
    ov = data.get("overlay")
    if isinstance(ov, dict):
        for key in ("accent", "text_color"):
            if is_old(ov.get(key)):
                ov[key] = BRAND_ACCENT
    sched = data.get("exposure_schedule")
    if isinstance(sched, dict) and sched.get("mode", "fixed") == "fixed":
        profiles = sched.get("profiles")
        if isinstance(profiles, list) and len(profiles) == 1:
            sched["mode"] = "day"


def save(cfg: dict, path: Path = None) -> None:
    path = path or CONFIG_PATH
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    os.replace(tmp, path)
