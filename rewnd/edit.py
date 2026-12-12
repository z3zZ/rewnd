"""Which frames go into the video: a session's non-destructive trim and cuts.

session.json can carry {"edit": {"start": n | null, "end": n | null, "cuts": [[a, b], ...]}}. The numbers
are the ones in the frame file names (1-based, stable, and what the export dialog shows), and every range
is inclusive. An edit only chooses which frames the exporter reads; nothing here touches a frame on disk,
so it can be changed or undone at any time.

Like Session.frame_ev, a damaged edit never breaks an export: values that aren't whole numbers are
ignored, reversed ranges are swapped, overlapping cuts are merged, and a missing or unreadable edit
means every frame. A null end means "through the last frame", so a session that is still recording
keeps its new frames.
"""

import math
import re
from bisect import bisect_right


def empty():
    return {"start": None, "end": None, "cuts": []}


def _int(v):
    """A whole number from JSON, or None. Booleans are ints in Python but never frame numbers."""
    if isinstance(v, bool):
        return None
    if isinstance(v, int):
        return v
    if isinstance(v, float) and math.isfinite(v) and v.is_integer():
        return int(v)
    return None


def merge(cuts):
    """Sorted, with overlapping and touching ranges joined: [[5, 9], [8, 12], [13, 14]] -> [[5, 14]]."""
    out = []
    for a, b in sorted(cuts):
        if out and a <= out[-1][1] + 1:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return out


def normalise(edit):
    """A clean edit from whatever session.json holds. Anything unusable is dropped, not guessed at."""
    out = empty()
    if not isinstance(edit, dict):
        return out
    start, end = _int(edit.get("start")), _int(edit.get("end"))
    start = start if start is not None and start > 1 else None    # starting at frame 1 is no trim
    end = end if end is not None and end >= 1 else None
    if start is not None and end is not None and start > end:
        start, end = end, start
    out["start"], out["end"] = start, end
    cuts = []
    raw = edit.get("cuts")
    for c in raw if isinstance(raw, (list, tuple)) else ():
        if isinstance(c, (list, tuple)) and len(c) == 2:
            a, b = _int(c[0]), _int(c[1])
        else:
            a = b = _int(c)   # a bare number is a one-frame cut
        if a is None or b is None:
            continue
        if a > b:
            a, b = b, a
        if b < 1:
            continue
        cuts.append([max(1, a), b])
    out["cuts"] = merge(cuts)
    return out


def is_empty(edit):
    e = normalise(edit)
    return e["start"] is None and e["end"] is None and not e["cuts"]


def keeper(edit):
    """keep(frame number) -> bool for this edit. Fast enough to run over 10,000+ frames per change.

    A frame whose name carries no number can't be addressed by an edit, so it is always kept.
    """
    e = normalise(edit)
    lo, hi, cuts = e["start"] or 1, e["end"], e["cuts"]
    starts = [a for a, _ in cuts]

    def keep(n):
        if n is None:
            return True
        if n < lo or (hi is not None and n > hi):
            return False
        i = bisect_right(starts, n) - 1
        return i < 0 or n > cuts[i][1]
    return keep


def kept_mask(numbers, edit):
    """[kept?] for each frame number in the list (None for frames without one)."""
    keep = keeper(edit)
    return [keep(n) for n in numbers]


def runs(mask, value=False):
    """(first, last) list indexes of each run of entries equal to value; removed regions by default."""
    out, begin = [], None
    for i, m in enumerate(mask):
        if m == value and begin is None:
            begin = i
        elif m != value and begin is not None:
            out.append((begin, i - 1))
            begin = None
    if begin is not None:
        out.append((begin, len(mask) - 1))
    return out


def kept_seconds(numbers, stamps, mask):
    """Recorded time the kept frames cover: the gaps between neighbouring frames that are both kept.
    So removing frames removes the time they spanned, and a cut never counts the time it skipped."""
    total, prev = 0.0, None
    for n, k in zip(numbers, mask):
        t = stamps.get(n) if (k and n is not None) else None
        if t is not None and prev is not None:
            total += max(0.0, t - prev)
        prev = t
    return total


# ---------- changes the export dialog makes ----------

def with_start(edit, n):
    """Trim the start to frame n (None clears it). A start past the end clears the end."""
    e = normalise(edit)
    e["start"] = n
    if n is not None and e["end"] is not None and n > e["end"]:
        e["end"] = None
    return normalise(e)


def with_end(edit, n):
    """Trim the end to frame n (None clears it). An end before the start clears the start."""
    e = normalise(edit)
    e["end"] = n
    if n is not None and e["start"] is not None and n < e["start"]:
        e["start"] = None
    return normalise(e)


def with_cut(edit, a, b):
    e = normalise(edit)
    e["cuts"].append([a, b])
    return normalise(e)


def without_cut(edit, i):
    e = normalise(edit)
    if 0 <= i < len(e["cuts"]):
        del e["cuts"][i]
    return e


def with_cuts(edit, cuts):
    e = normalise(edit)
    e["cuts"] = cuts
    return normalise(e)


# ---------- the "remove frames" text field ----------

_DASHES = re.compile(r"\s*(?:-|–|—|\.\.|\bto\b)\s*")
_TOKEN = re.compile(r"^(\d*)(-?)(\d*)$")


def parse_ranges(text, last=None):
    """Cuts from text like "120-180, 400, 950-". Raises ValueError with a short, lowercase reason.

    "950-" runs to the last frame and "-50" from the first. Numbers can be split by commas,
    semicolons or spaces; "–", "—", ".." and "to" work as dashes. Ranges may be written backwards.
    """
    flat = _DASHES.sub("-", text.strip().lower())
    cuts = []
    for tok in (t for t in re.split(r"[,;\s]+", flat) if t):
        m = _TOKEN.match(tok)
        if not m or not (m.group(1) or m.group(3)) or (not m.group(2) and not m.group(1)):
            raise ValueError(f"can't read “{tok}”. try 120-180, 400")
        a = int(m.group(1)) if m.group(1) else 1
        if m.group(2):
            if m.group(3):
                b = int(m.group(3))
            elif last is not None:
                b = last
            else:
                raise ValueError(f"“{tok}” needs an end frame")
        else:
            b = a
        a, b = min(a, b), max(a, b)
        if a < 1:
            raise ValueError("frames start at 1")
        if last is not None and b > last:
            raise ValueError(f"there's no frame {b:,}. the last is {last:,}")
        cuts.append([a, b])
    return merge(cuts)


def format_ranges(cuts):
    """The text field's form of a list of cuts: [[120, 180], [400, 400]] -> "120-180, 400"."""
    return ", ".join(str(a) if a == b else f"{a}-{b}" for a, b in normalise({"cuts": cuts})["cuts"])
