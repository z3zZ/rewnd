"""Merge sessions: join recordings that got split in two into one new session.

A recording stopped by mistake, or restarted after a crash, ends up as two (or more) sessions. Merging
COPIES their frames into a new session, ordered by capture time and renumbered 1..N, with a fresh
frames.jsonl that keeps every frame's original time and exposure value. The sources are only ever read:
nothing here moves, renames, edits or deletes anything in them. Getting rid of the originals is a
separate step the user asks for afterwards (remove_originals), and even that only uses the system's
Recycle Bin / Trash, never a permanent delete.

The new session is built in a ".merging-…" folder inside the sessions folder (list_sessions skips dot
folders) and renamed to its real name only once every frame is copied and checked, so a merge that
fails, is cancelled or is cut short by a crash never shows up as a half-finished session.

No Qt in here except inside remove_originals, so the core stays importable and testable without it.
"""

import copy
import json
import os
import shutil
import struct
import sys
import tempfile
import time
from datetime import datetime
from pathlib import Path

from rewnd import edit as frame_edit
from rewnd.session import Session, frame_name, frame_number

TMP_PREFIX = ".merging-"
GAP_WARN = 60.0                    # seconds between sessions before the stopwatch jump is worth a word
SPACE_MARGIN = 64 * 1024 * 1024    # free space kept spare on top of what the copy needs (plus 1%)
STALE_AFTER = 24 * 3600            # a .merging- folder this old is left over from a crash
META_KEYS_DROPPED = ("title", "started", "ended", "edit", "parts", "merged_from")


class MergeError(RuntimeError):
    pass


class NotEnoughSpace(MergeError):
    pass


class MergeCancelled(Exception):
    pass


# ---------- reading the sources ----------

def _log(session):
    """{frame number: (t, ev)} straight from frames.jsonl, values untouched (None when missing).
    Bad lines are skipped, like Session.timestamps does; a later line for the same frame wins."""
    out = {}
    log = session.path / "frames.jsonl"
    try:
        text = log.read_text(encoding="utf-8", errors="replace") if log.exists() else ""
    except OSError:
        return out
    for line in text.splitlines():
        try:
            rec = json.loads(line)
            idx = int(rec["i"])
        except Exception:
            continue
        t, ev = rec.get("t"), rec.get("ev")
        t = t if isinstance(t, (int, float)) and not isinstance(t, bool) else None
        ev = ev if isinstance(ev, (int, float)) and not isinstance(ev, bool) else None
        out[idx] = (t, ev)
    return out


def jpeg_size(path):
    """(width, height) from a JPEG's header without decoding it; None if it can't be read."""
    try:
        with open(path, "rb") as f:
            if f.read(2) != b"\xff\xd8":
                return None
            while True:
                b = f.read(1)
                while b and b != b"\xff":
                    b = f.read(1)
                while b == b"\xff":
                    b = f.read(1)
                if not b:
                    return None
                m = b[0]
                if m == 0x01 or 0xD0 <= m <= 0xD8:     # markers without a length
                    continue
                seg = f.read(2)
                if len(seg) < 2:
                    return None
                n = struct.unpack(">H", seg)[0]
                if 0xC0 <= m <= 0xCF and m not in (0xC4, 0xC8, 0xCC):   # start of frame
                    data = f.read(5)
                    if len(data) < 5:
                        return None
                    h, w = struct.unpack(">xHH", data)
                    return (w, h) if w and h else None
                f.seek(n - 2, 1)
    except OSError:
        return None


def _frame_size(path):
    size = jpeg_size(path)
    if size is None:
        try:
            import cv2
            img = cv2.imread(str(path))
            if img is not None:
                size = (img.shape[1], img.shape[0])
        except Exception:
            pass
    return size


class _Source:
    """One session as the merge sees it: a snapshot of its frames, their times and sizes."""

    def __init__(self, session):
        self.session = session
        self.frames = session.frames()
        self.numbers = [frame_number(p) for p in self.frames]
        log = _log(session)
        if not log:   # old sessions without a log: file times, as Session.timestamps does
            log = {n: (round(p.stat().st_mtime, 3), None) for p, n in zip(self.frames, self.numbers)
                   if n is not None}
        self.t = [log.get(n, (None, None))[0] if n is not None else None for n in self.numbers]
        self.ev = [log.get(n, (None, None))[1] if n is not None else None for n in self.numbers]
        self.bytes = [p.stat().st_size for p in self.frames]
        known = [t for t in self.t if t is not None]
        self.first = known[0] if known else None
        self.last = known[-1] if known else None
        try:
            self.started = float(session.started())
        except Exception:
            self.started = self.first or 0.0
        # The time each frame is sorted by: its own, or the one before it when missing, and never
        # earlier than the frame before it (a clock that stepped back). So a session's frames always
        # stay in their own order, and only the order between sessions comes from the clock.
        self.key, run = [], None
        for t in self.t:
            if t is not None:
                run = t if run is None else max(run, t)
            self.key.append(run)
        fill = self.first if self.first is not None else self.started
        self.key = [fill if k is None else k for k in self.key]
        self.sort_first = self.key[0] if self.key else self.started

    @property
    def edit(self):
        return frame_edit.normalise(self.session.meta.get("edit"))


def _sources(sessions):
    """Distinct sessions, those with frames ordered by start time, and those without any."""
    seen, out = set(), []
    for s in sessions:
        try:
            key = Path(s.path).resolve()
        except OSError:
            key = Path(s.path)
        if key not in seen:
            seen.add(key)
            out.append(_Source(s))
    empty = [src for src in out if not src.frames]
    full = [src for src in out if src.frames]
    full.sort(key=lambda src: (src.sort_first, src.started, src.session.path.name))
    return full, empty


def _order(sources):
    """[(source index, position)] for every frame, by capture time. Ties keep session order, then
    frame order. Returns it and whether the sessions' frames interleave."""
    order = sorted(((k, si, pos) for si, src in enumerate(sources) for pos, k in enumerate(src.key)),
                   key=lambda x: (x[0], x[1], x[2]))
    order = [(si, pos) for _, si, pos in order]
    interleaved = any(order[i][0] > order[i + 1][0] for i in range(len(order) - 1))
    return order, interleaved


def span(sec):
    """2h 10m, 14m, 40s: the way the library writes durations."""
    sec = int(round(max(0.0, sec)))
    h, rem = divmod(sec, 3600)
    m = rem // 60
    if h:
        return f"{h}h {m:02d}m"
    if m:
        return f"{m}m"
    return f"{sec}s"


def _free(root):
    p = Path(root).expanduser()
    while not p.exists() and p != p.parent:
        p = p.parent
    return shutil.disk_usage(p).free


def needed_bytes(frame_bytes, n_frames):
    """What a merge writes: the frames, the log and session.json; plus the margin kept spare."""
    data = frame_bytes + n_frames * 48 + 64 * 1024
    return data, data + SPACE_MARGIN + data // 100


# ---------- the plan the dialog shows ----------

def plan_merge(sessions, root=None):
    """What merging these sessions would do, for the review screen. Reads only.

    Returns a dict: "sessions" (one dict per session with frames, in merge order), "skipped" (sessions
    with no frames), "frames", "frame_bytes", "bytes_needed" (with the margin), "free" (None if the
    destination can't be checked), "enough_space", "videos" (exported videos inside the sessions, which
    aren't copied), "edits" (sessions with a trim or cuts), "interleaved" and "warnings" (lowercase
    sentences). Raises ValueError when fewer than two sessions have frames.
    """
    full, empty = _sources(sessions)
    if len(full) < 2:
        raise ValueError("pick at least two sessions that have frames to merge.")
    order, interleaved = _order(full)
    rows = []
    for src in full:
        s = src.session
        try:
            size = s.size_bytes()
        except OSError:
            size = sum(src.bytes)
        rows.append({
            "session": s, "name": s.path.name, "title": s.title, "frames": len(src.frames),
            "first": src.first, "last": src.last, "size": size, "frame_bytes": sum(src.bytes),
            "interval": s.meta.get("interval"), "frame_size": _frame_size(src.frames[0]),
            "videos": len(s.videos()), "edit": not frame_edit.is_empty(src.edit),
        })
    frames = sum(r["frames"] for r in rows)
    fbytes = sum(r["frame_bytes"] for r in rows)
    _, need = needed_bytes(fbytes, frames)
    free = None
    if root is not None:
        try:
            free = _free(root)
        except OSError:
            free = None

    warnings = []
    sizes = []
    for r in rows:
        if r["frame_size"] and r["frame_size"] not in sizes:
            sizes.append(r["frame_size"])
    if len(sizes) > 1:
        warnings.append("the sessions have different frame sizes (" + ", ".join(f"{w}×{h}" for w, h in sizes)
                        + "). the video will scale them to match.")
    intervals = []
    for r in rows:
        if r["interval"] and r["interval"] not in intervals:
            intervals.append(r["interval"])
    if len(intervals) > 1:
        every = ", ".join(f"every {i:g}s" for i in intervals)
        warnings.append(f"the sessions were shot at different intervals ({every}), "
                        "so the parts will play at different speeds.")
    if interleaved:
        msg = "some sessions overlap in time, so their frames will be interleaved by capture time."
        if any(r["edit"] for r in rows):
            msg += " their trims and cuts can't be carried over."
        warnings.append(msg)
    else:
        for a, b in zip(full, full[1:]):
            if a.last is not None and b.first is not None and b.first - a.last > GAP_WARN:
                gap = span(b.first - a.last)
                warnings.append(f"there's {gap} between “{a.session.title.lower()}” and "
                                f"“{b.session.title.lower()}”. the stopwatch will jump forward by {gap}.")
    for src in empty:
        warnings.append(f"“{src.session.title.lower()}” has no frames, so it's skipped.")
    if free is not None and free < need:
        warnings.append(f"not enough free space: this needs {human_bytes(need)}, and there's {human_bytes(free)}.")

    return {
        "sessions": rows, "skipped": [src.session for src in empty], "frames": frames,
        "frame_bytes": fbytes, "bytes_needed": need, "free": free,
        "enough_space": free is None or free >= need,
        "videos": sum(r["videos"] for r in rows), "edits": sum(1 for r in rows if r["edit"]),
        "interleaved": interleaved, "warnings": warnings,
        "first": next((r["first"] for r in rows if r["first"] is not None), None),
        "last": max((r["last"] for r in rows if r["last"] is not None), default=None),
    }


def human_bytes(n):
    n = float(n or 0)
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1000 or unit == "GB":
            return f"{n:.0f} {unit}" if unit in ("B", "KB") else f"{n:.1f} {unit}"
        n /= 1000
    return f"{n:.1f} TB"


# ---------- carrying trims and cuts over ----------

def translate_edits(sources, offsets):
    """The sources' edits as one edit in the merged numbering, for sources that follow one another.

    Each source's removed frames are worked out with its own edit, then written as ranges of new
    numbers: the first source's trimmed head stays a start and the last source's trimmed tail stays
    an end (so the merged session's own trim handles work as before); everything else is a cut. Works
    on positions, not numbers, so gaps in a source's numbering can't shift anything.
    """
    out = frame_edit.empty()
    removed = []   # new numbers, in order
    last = len(sources) - 1
    for si, (src, off) in enumerate(zip(sources, offsets)):
        e = src.edit
        if frame_edit.is_empty(e):
            continue
        keep = frame_edit.keeper(e)
        lo, hi = e["start"], e["end"]
        head = tail = 0
        if lo is not None:
            while head < len(src.numbers) and src.numbers[head] is not None and src.numbers[head] < lo:
                head += 1
        if hi is not None:
            while tail < len(src.numbers) - head and src.numbers[-1 - tail] is not None and src.numbers[-1 - tail] > hi:
                tail += 1
        n = len(src.numbers)
        for pos, num in enumerate(src.numbers):
            if num is None or keep(num):
                continue
            new = off + pos + 1
            if si == 0 and pos < head and head < n:
                continue    # becomes the start, below
            if si == last and pos >= n - tail and tail < n:
                continue    # becomes the end, below
            removed.append(new)
        if si == 0 and 0 < head < n:
            out["start"] = off + head + 1
        if si == last and 0 < tail < n:
            out["end"] = off + n - tail
    cuts = []
    for num in removed:
        if cuts and num == cuts[-1][1] + 1:
            cuts[-1][1] = num
        else:
            cuts.append([num, num])
    out["cuts"] = cuts
    return frame_edit.normalise(out)


# ---------- the merge ----------

def _final_path(root, started):
    try:
        stem = datetime.fromtimestamp(started).strftime("%Y-%m-%d_%H-%M-%S") + "_merged"
    except Exception:
        stem = datetime.now().strftime("%Y-%m-%d_%H-%M-%S") + "_merged"
    path, n = root / stem, 2
    while path.exists():
        path = root / f"{stem}_{n}"
        n += 1
    return path


def _meta(sources, interleaved, offsets, title):
    first = sources[0].session
    meta = copy.deepcopy(first.meta) if isinstance(first.meta, dict) else {}
    for k in META_KEYS_DROPPED:
        meta.pop(k, None)
    meta.setdefault("app", "rewnd")
    meta.setdefault("version", 1)
    starts = [src.started for src in sources if src.started]
    stamps = [src.first for src in sources if src.first is not None]
    meta["started"] = min(starts + stamps) if (starts or stamps) else time.time()
    ends = [e for e in (src.session.meta.get("ended") for src in sources) if isinstance(e, (int, float))]
    lasts = [src.last for src in sources if src.last is not None]
    meta["ended"] = max(ends + lasts) if (ends or lasts) else None
    # The name typed in the dialog, else the first session's own name, else none (the date shows).
    own = first.meta.get("title") if isinstance(first.meta, dict) else None
    title = (title or "").strip() or (own.strip() if isinstance(own, str) else "")
    meta["title"] = title
    merged_from = []
    for src in sources:
        entry = {"name": src.session.path.name, "frames": len(src.frames), "started": src.started}
        if not frame_edit.is_empty(src.edit):
            entry["edit"] = src.edit   # kept for the record, in that session's own numbering
        merged_from.append(entry)
    meta["merged_from"] = merged_from
    if not interleaved:
        parts = []
        for si, (src, off) in enumerate(zip(sources, offsets)):
            if si:
                parts.append({"resumed": src.first if src.first is not None else src.key[0], "from_frame": off + 1})
            # a source that was itself resumed (or merged) keeps its own joins, renumbered
            for p in src.session.meta.get("parts") or ():
                try:
                    num = int(p["from_frame"])
                except Exception:
                    continue
                pos = next((i for i, n in enumerate(src.numbers) if n is not None and n >= num), None)
                if pos:
                    parts.append({"resumed": p.get("resumed"), "from_frame": off + pos + 1})
        if parts:
            meta["parts"] = sorted(parts, key=lambda p: p["from_frame"])
    return meta


def merge_sessions(sessions, root, title=None, progress=None, cancel=None):
    """Copy these sessions into one new session in root and return it.

    progress(done, total) is called now and then while frames are copied; cancel is anything with an
    is_set() (a threading.Event). Raises ValueError for fewer than two sessions with frames,
    NotEnoughSpace, MergeCancelled, or MergeError/OSError on failure. Whatever happens, the sources are
    only read, and the only folder ever removed is the .merging- folder this call made.

    The returned Session has a .notes list: lowercase sentences worth showing (dropped edits, say).
    """
    root = Path(root).expanduser()
    sources, _ = _sources(sessions)
    if len(sources) < 2:
        raise ValueError("pick at least two sessions that have frames to merge.")
    order, interleaved = _order(sources)
    total = len(order)
    fbytes = sum(sum(src.bytes) for src in sources)
    root.mkdir(parents=True, exist_ok=True)
    _, need = needed_bytes(fbytes, total)
    free = _free(root)
    if free < need:
        raise NotEnoughSpace(f"not enough free space: this merge needs {human_bytes(need)} "
                             f"and there's {human_bytes(free)}.")

    offsets, acc = [], 0
    for src in sources:
        offsets.append(acc)
        acc += len(src.frames)
    notes = []
    edited = any(not frame_edit.is_empty(src.edit) for src in sources)
    if interleaved:
        edit = frame_edit.empty()
        if edited:
            notes.append("the sessions overlap in time, so their trims and cuts weren't carried over.")
    else:
        edit = translate_edits(sources, offsets)
    meta = _meta(sources, interleaved, offsets, title)
    if not frame_edit.is_empty(edit):
        meta["edit"] = edit

    tmp = Path(tempfile.mkdtemp(prefix=TMP_PREFIX, dir=str(root)))
    try:
        frames_dir = tmp / "frames"
        frames_dir.mkdir()
        step = max(1, total // 200)
        lines, expected = [], []
        for new, (si, pos) in enumerate(order, 1):
            if cancel is not None and cancel.is_set():
                raise MergeCancelled()
            src = sources[si]
            dst = frames_dir / frame_name(new)
            shutil.copy2(src.frames[pos], dst)
            expected.append((dst, src.frames[pos], src.bytes[pos]))
            rec = {"i": new}
            if src.t[pos] is not None:
                rec["t"] = src.t[pos]
            if src.ev[pos] is not None:
                rec["ev"] = src.ev[pos]
            lines.append(json.dumps(rec))
            if progress and (new % step == 0 or new == total):
                progress(new, total)
        if cancel is not None and cancel.is_set():
            raise MergeCancelled()
        with open(tmp / "frames.jsonl", "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")
        (tmp / "session.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")

        # Check everything before it becomes a session.
        on_disk = sum(1 for _ in frames_dir.iterdir())
        if on_disk != total:
            raise MergeError(f"the copy has {on_disk} frames instead of {total}.")
        for dst, srcp, size in expected:
            got = dst.stat().st_size
            if got != size or got != srcp.stat().st_size:
                raise MergeError(f"{dst.name} didn't copy completely.")
        with open(tmp / "frames.jsonl", encoding="utf-8") as f:
            n_lines = sum(1 for line in f if line.strip())
        if n_lines != total:
            raise MergeError("the frame log didn't write completely.")
        if json.loads((tmp / "session.json").read_text(encoding="utf-8")).get("merged_from") is None:
            raise MergeError("session.json didn't write completely.")
        if cancel is not None and cancel.is_set():
            raise MergeCancelled()
        final = _final_path(root, meta["started"])
        os.rename(tmp, final)
    except BaseException:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    merged = Session.open(final)
    merged.notes = notes
    return merged


def cleanup_stale(root, older_than=STALE_AFTER):
    """Remove .merging- folders left behind by a merge that crashed, once they're a day old.
    They only ever hold copies. Returns how many went; never raises."""
    gone = 0
    try:
        entries = list(Path(root).expanduser().iterdir())
    except OSError:
        return 0
    now = time.time()
    for d in entries:
        try:
            if not d.name.startswith(TMP_PREFIX) or d.is_symlink() or not d.is_dir():
                continue
            newest = max([d.stat().st_mtime] + [p.stat().st_mtime for p in d.iterdir()])
            if now - newest > older_than:
                shutil.rmtree(d)
                gone += 1
        except OSError:
            continue
    return gone


# ---------- the originals, afterwards ----------

TRASH_NAME = "recycle bin" if sys.platform.startswith("win") else "trash"


def _windows_refusal(path):
    """Why Windows might delete this folder for good instead of recycling it, or None if it looks safe.

    Asked to recycle something it can't (a network or removable drive, a disabled or too-small Recycle
    Bin), Windows can delete it permanently without asking. So check first, and when unsure, say no.
    """
    try:
        import ctypes
        import winreg
        p = os.path.abspath(str(path))
        if p.startswith("\\\\"):
            return "it's on a network folder, which has no recycle bin"
        drive = os.path.splitdrive(p)[0] + "\\"
        if ctypes.windll.kernel32.GetDriveTypeW(drive) != 3:   # DRIVE_FIXED
            return "it's on a drive without a recycle bin"
        try:
            k = winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Policies\Explorer")
            if winreg.QueryValueEx(k, "NoRecycleFiles")[0] == 1:
                return "the recycle bin is turned off"
        except OSError:
            pass
        buf = ctypes.create_unicode_buffer(64)
        capacity = None
        if ctypes.windll.kernel32.GetVolumeNameForVolumeMountPointW(drive, buf, 64):
            guid = buf.value[buf.value.find("{"):buf.value.find("}") + 1]
            try:
                k = winreg.OpenKey(winreg.HKEY_CURRENT_USER,
                                   r"Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket\Volume" + "\\" + guid)
                try:
                    if winreg.QueryValueEx(k, "NukeOnDelete")[0] == 1:
                        return "the recycle bin is set to delete files straight away"
                except OSError:
                    pass
                try:
                    capacity = int(winreg.QueryValueEx(k, "MaxCapacity")[0]) * 1024 * 1024
                except OSError:
                    pass
            except OSError:
                pass
        if capacity is None:   # the default is at least 5% of the drive
            capacity = shutil.disk_usage(drive).total * 5 // 100
        size = sum(f.stat().st_size for f in Path(p).rglob("*") if f.is_file())
        if size > capacity:
            return "it's bigger than the recycle bin can hold"
        return None
    except Exception:
        return "couldn't check the recycle bin"


def _trash(path):
    """Move one folder to the Recycle Bin / Trash with Qt. True only if it's gone from where it was."""
    from PySide6.QtCore import QFile
    ok = bool(QFile.moveToTrash(str(path)))
    return ok and not Path(path).exists()


def remove_originals(sessions):
    """Move each session's folder to the system Recycle Bin / Trash, where it can be restored.

    Never deletes anything for good: when the trash isn't available, or Windows might not recycle the
    folder, or the move fails, that folder is left exactly where it is. Returns (moved, not_moved), where
    not_moved is a list of (session, reason).
    """
    moved, not_moved = [], []
    for s in sessions:
        path = Path(s.path)
        if not path.is_dir():
            not_moved.append((s, "it isn't there any more"))
            continue
        if sys.platform.startswith("win"):
            why = _windows_refusal(path)
            if why:
                not_moved.append((s, why))
                continue
        try:
            if _trash(path):
                moved.append(s)
            else:
                not_moved.append((s, f"the {TRASH_NAME} wouldn't take it"))
        except Exception as e:
            not_moved.append((s, str(e) or f"the {TRASH_NAME} wouldn't take it"))
    return moved, not_moved


def still_safe_to_remove(merged, sessions, is_live=None):
    """Which originals can go now: (ok, [(session, reason)]). A source that is recording again, or has
    gained frames since the merge, holds frames the merged session doesn't, so it stays."""
    counts = {e.get("name"): e.get("frames") for e in (merged.meta.get("merged_from") or [])}
    ok, keep = [], []
    for s in sessions:
        name = Path(s.path).name
        if name not in counts:
            keep.append((s, "it wasn't part of the merge"))
        elif is_live is not None and is_live(s):
            keep.append((s, "it's recording right now"))
        elif len(s.frames()) != counts[name]:
            keep.append((s, "it has new frames since the merge"))
        else:
            ok.append(s)
    return ok, keep
