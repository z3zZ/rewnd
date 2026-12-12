"""A session is one recording: a folder with frames/, a frames.jsonl log and session.json."""

import json
import math
import os
import re
import shutil
import time
from bisect import bisect_right
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

from rewnd import edit as frame_edit

FRAME_GLOB = "frame_*.jpg"
FRAME_RE = re.compile(r"frame_(\d+)\.jpg$")


def frame_name(idx):
    return f"frame_{idx:06d}.jpg"


def frame_number(path):
    """The number in a frame's file name (frame_000120.jpg -> 120), or None."""
    m = FRAME_RE.search(Path(path).name)
    return int(m.group(1)) if m else None


@dataclass
class Session:
    path: Path
    meta: dict = field(default_factory=dict)

    # ---------- creation ----------

    @classmethod
    def create(cls, root, settings):
        root = Path(root).expanduser()
        name = datetime.now().strftime("%Y-%m-%d_%H-%M-%S")
        path = root / name
        n = 2
        while path.exists():
            path = root / f"{name}_{n}"
            n += 1
        (path / "frames").mkdir(parents=True)
        s = cls(path, {
            "app": "rewnd",
            "version": 1,
            "title": "",
            "started": time.time(),
            "ended": None,
            "interval": settings["capture"]["interval"],
            "camera": settings["capture"].get("camera"),
            "resolution": settings["capture"].get("resolution"),
            "look": settings["look"],
            "overlay": settings["overlay"],
            "export": settings["export"],
            "exposure_schedule": settings.get("exposure_schedule"),
        })
        s.save_meta()
        return s

    @classmethod
    def open(cls, path):
        return cls(Path(path), _read_meta(Path(path)))

    def save_meta(self):
        # The edit belongs to the export dialog, which can save it through a different Session object
        # for the same folder (the library's, while the recorder still holds its own). Keep the one on
        # disk when this object never loaded one, and adopt it, so stopping a recording neither wipes a
        # trim made meanwhile nor auto-exports without it.
        if "edit" not in self.meta:
            on_disk = _read_meta(self.path).get("edit")
            if on_disk is not None:
                self.meta["edit"] = on_disk
        self._write(self.meta)

    def update_meta(self, **keys):
        """Set only these keys, on top of session.json as it is on disk now.

        For the export dialog: the recorder may have written other keys (like "ended") since this
        object was read, and a whole-object save would put the old values back.
        """
        self.meta.update(keys)
        merged = _read_meta(self.path) or dict(self.meta)
        merged.update(keys)
        self._write(merged)
        self.meta.update(merged)

    def _write(self, meta):
        tmp = self.path / "session.json.tmp"
        tmp.write_text(json.dumps(meta, indent=2), encoding="utf-8")
        os.replace(tmp, self.path / "session.json")

    # ---------- frames ----------

    @property
    def frames_dir(self):
        d = self.path / "frames"
        return d if d.is_dir() else self.path

    def frames(self):
        return sorted(self.frames_dir.glob(FRAME_GLOB))

    def edit(self):
        """This session's trim and cuts, cleaned up (see rewnd/edit.py). Empty means every frame."""
        return frame_edit.normalise(self.meta.get("edit"))

    def kept_frames(self, frames=None):
        """The frames the edit keeps, in order. Pass frames to filter a list you already have, instead
        of listing the folder again. Removed frames stay on disk; they are only left out of exports."""
        frames = self.frames() if frames is None else frames
        keep = frame_edit.keeper(self.meta.get("edit"))
        return [p for p in frames if keep(frame_number(p))]

    def next_index(self):
        last = 0
        for p in self.frames_dir.glob(FRAME_GLOB):
            m = FRAME_RE.search(p.name)
            if m:
                last = max(last, int(m.group(1)))
        return last + 1

    def log_frame(self, idx, ts, ev=0.0):
        """ev: stops of exposure the camera couldn't hit itself, applied when rendering."""
        rec = {"i": idx, "t": round(ts, 3)}
        if ev and abs(ev) >= 0.005:
            rec["ev"] = round(float(ev), 3)
        with open(self.path / "frames.jsonl", "a", encoding="utf-8") as f:
            f.write(json.dumps(rec) + "\n")

    MAX_EV = 1.0  # the engine never logs more than a stop; anything bigger is damage, not data

    def frame_ev(self):
        """{frame index: exposure compensation in stops} for frames that have one.

        Missing or unreadable values mean 0 (the frame renders as captured), so a damaged log can
        cost a little smoothness but never breaks an export: bad lines are skipped, non-numbers and
        NaN/inf are ignored, and out-of-range values are clamped to ±MAX_EV.
        """
        out = {}
        log = self.path / "frames.jsonl"
        try:
            text = log.read_text(encoding="utf-8", errors="replace") if log.exists() else ""
        except OSError:
            return out
        for line in text.splitlines():
            try:
                rec = json.loads(line)
                ev = float(rec.get("ev", 0) or 0)
                idx = int(rec["i"])
            except Exception:
                continue
            if ev and math.isfinite(ev):
                out[idx] = max(-self.MAX_EV, min(self.MAX_EV, ev))
        return out

    def timestamps(self):
        """{frame index: capture time}. Old sessions without a log fall back to file times."""
        out = {}
        log = self.path / "frames.jsonl"
        if log.exists():
            for line in log.read_text(encoding="utf-8").splitlines():
                try:
                    rec = json.loads(line)
                    out[int(rec["i"])] = float(rec["t"])
                except Exception:
                    continue
        if not out:
            for p in self.frames():
                m = FRAME_RE.search(p.name)
                if m:
                    out[int(m.group(1))] = p.stat().st_mtime
        return out

    # ---------- info ----------

    @property
    def title(self):
        if self.meta.get("title"):
            return self.meta["title"]
        try:
            return datetime.fromtimestamp(self.started()).strftime("%a %d %b, %H:%M")
        except Exception:
            return self.path.name

    def started(self):
        ts = self.meta.get("started")
        if ts:
            return ts
        fr = self.frames()
        return fr[0].stat().st_mtime if fr else self.path.stat().st_mtime

    def duration(self):
        stamps = self.timestamps()
        if len(stamps) < 2:
            return 0.0
        return max(stamps.values()) - min(stamps.values())

    def last_shot(self):
        """Capture time of the newest frame, or None when there are none."""
        stamps = self.timestamps()
        return max(stamps.values()) if stamps else None

    def part_starts(self):
        """First frame number of each continuation (see begin_part), sorted. Bad entries are skipped."""
        out = set()
        for p in self.meta.get("parts") or ():
            n = p.get("from_frame") if isinstance(p, dict) else None
            if isinstance(n, int) and not isinstance(n, bool) and n > 1:
                out.add(n)
        return sorted(out)

    def recorded_seconds(self):
        """Time actually spent recording: each part's own first-to-last span, added up, so the gap
        between a stop (or a crash) and carrying on isn't counted. Same as duration() for one part."""
        stamps = self.timestamps()
        starts = self.part_starts()
        spans = {}
        for i, t in stamps.items():
            k = bisect_right(starts, i)
            lo, hi = spans.get(k, (t, t))
            spans[k] = (min(lo, t), max(hi, t))
        return sum(hi - lo for lo, hi in spans.values())

    def begin_part(self, now=None):
        """Mark this session as recording again, for carrying on into it.

        Written on top of session.json as it is on disk: "ended" goes back to None, a
        {"resumed", "from_frame"} entry is added to "parts", and a trim end is cleared (start and
        cuts stay) because it would leave every new frame out of the video. "started" is untouched.
        Returns (first new frame number, whether a trim end was cleared). Frames are never touched.
        """
        on_disk = _read_meta(self.path)
        first = self.next_index()
        parts = [p for p in (on_disk.get("parts") or []) if isinstance(p, dict)]
        parts.append({"resumed": round(time.time() if now is None else now, 3), "from_frame": first})
        keys = {"ended": None, "parts": parts}
        edit = on_disk.get("edit")
        cleared = isinstance(edit, dict) and frame_edit.normalise(edit)["end"] is not None
        if cleared:
            keys["edit"] = dict(edit, end=None)
        self.update_meta(**keys)
        return first, cleared

    def videos(self):
        return sorted(self.path.glob("*.mp4"), key=lambda p: p.stat().st_mtime, reverse=True)

    def size_bytes(self):
        return sum(p.stat().st_size for p in self.path.rglob("*") if p.is_file())

    def delete(self):
        shutil.rmtree(self.path)


def _read_meta(path):
    """session.json as a dict; {} when it is missing or unreadable."""
    mp = Path(path) / "session.json"
    try:
        meta = json.loads(mp.read_text(encoding="utf-8")) if mp.exists() else {}
    except Exception:
        meta = {}
    return meta if isinstance(meta, dict) else {}


def list_sessions(root):
    root = Path(root).expanduser()
    if not root.is_dir():
        return []
    out = []
    for d in root.iterdir():
        if not d.is_dir() or d.name.startswith("."):   # dot folders: e.g. a merge still being written
            continue
        if (d / "session.json").exists() or any((d / "frames").glob(FRAME_GLOB)) or any(d.glob(FRAME_GLOB)):
            out.append(Session.open(d))
    out.sort(key=lambda s: s.started(), reverse=True)
    return out
